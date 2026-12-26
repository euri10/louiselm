local MiniTest = require("mini.test")
local Beads = require("louiselm.ui.beads")

local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim
local original_executable = nvim.fn.executable
local original_expand = nvim.fn.expand
local original_glob = nvim.fn.glob
local original_input = nvim.ui.input
local original_schedule = nvim.schedule
local original_system = nvim.system
local source_buffers = {}

local function delete_test_buffers()
  for _, buffer in ipairs(nvim.api.nvim_list_bufs()) do
    local name = nvim.api.nvim_buf_get_name(buffer)
    if name:match("^louiselm://beads/") then
      nvim.api.nvim_buf_delete(buffer, { force = true })
    end
  end
  for _, buffer in ipairs(source_buffers) do
    if nvim.api.nvim_buf_is_valid(buffer) then
      nvim.api.nvim_buf_delete(buffer, { force = true })
    end
  end
  source_buffers = {}
end

---@param name string
---@return integer? buffer
local function find_buffer(name)
  for _, buffer in ipairs(nvim.api.nvim_list_bufs()) do
    if nvim.api.nvim_buf_get_name(buffer) == name then
      return buffer
    end
  end
end

---@param lines string[]
---@param column integer Zero-based cursor column.
---@return integer buffer
local function source_buffer(lines, column)
  local buffer = nvim.api.nvim_create_buf(false, true)
  source_buffers[#source_buffers + 1] = buffer
  nvim.api.nvim_set_option_value("filetype", "louiselm-session", { buf = buffer })
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  nvim.api.nvim_set_current_buf(buffer)
  nvim.api.nvim_win_set_cursor(0, { 1, column })
  return buffer
end

---@return table[] calls
local function fake_system()
  local calls = {}
  nvim.fn.executable = function(program)
    return program == "br" and 1 or original_executable(program)
  end
  rawset(nvim, "system", function(command, options, on_exit)
    if command[1] ~= "br" then
      return original_system(command, options, on_exit)
    end
    calls[#calls + 1] = { command = command, options = options, on_exit = on_exit }
    return {}
  end)
  return calls
end

local function complete_where(calls, scheduled, prefix)
  calls[1].on_exit({ code = 0, signal = 0, stdout = '{"prefix":"' .. prefix .. '"}', stderr = "" })
  scheduled[1]()
end

---Deliver a process completion without pumping its main-loop work yet.
---@param callback fun()
---@return fun() finish Pump the real scheduler after checking pre-display/disposal state.
local function complete_in_fast_event(callback)
  -- A global capture steals unrelated callbacks and can overshoot an exact
  -- count (louiselm-bk3zs). Use Neovim's fast-only wait instead.
  rawset(nvim, "schedule", original_schedule)
  local delivered, finished, unrelated_ran = false, false, false
  local was_fast, succeeded, callback_error
  local timer = assert(nvim.uv.new_timer())
  MiniTest.finally(function()
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
  end)
  timer:start(0, 0, function()
    timer:stop()
    timer:close()
    was_fast = nvim.in_fast_event()
    nvim.schedule(function()
      unrelated_ran = true
    end)
    succeeded, callback_error = pcall(callback)
    delivered = true
    nvim.schedule(function()
      finished = true
    end)
  end)
  assert(
    nvim.wait(1000, function()
      return delivered
    end, 10, true),
    "process completion timer was not delivered"
  )
  MiniTest.expect.equality(was_fast, true)
  assert(succeeded, callback_error)
  MiniTest.expect.equality(unrelated_ran, false)
  return function()
    assert(
      nvim.wait(1000, function()
        return finished
      end, 10),
      "scheduled process completion did not finish"
    )
    MiniTest.expect.equality(unrelated_ran, true)
  end
end

---Fake sibling `.beads/beads.db` discovery: `db_paths` is returned verbatim
---for every glob call, regardless of the root pattern requested.
---@param db_paths string[]
local function fake_glob(db_paths)
  nvim.fn.expand = function(value)
    return value
  end
  nvim.fn.glob = function(_, _, list)
    if list then
      return db_paths
    end
    return table.concat(db_paths, "\n")
  end
end

---@param code string
---@param message string
---@return string stderr
local function cli_error(code, message)
  return nvim.json.encode({ error = { code = code, message = message } })
end

T["beads"] = MiniTest.new_set({
  hooks = {
    post_case = function()
      nvim.fn.executable = original_executable
      nvim.fn.expand = original_expand
      nvim.fn.glob = original_glob
      nvim.ui.input = original_input
      rawset(nvim, "schedule", original_schedule)
      rawset(nvim, "system", original_system)
      delete_test_buffers()
    end,
  },
})

T["beads"]["opens the Beads issue under the cursor after the process callback is scheduled"] = function()
  local buffer = source_buffer({ "Fix louiselm-kpod today" }, 8)
  local calls = fake_system()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  assert(Beads.inspect(buffer))

  MiniTest.expect.equality(calls[1].command, { "br", "where", "--json" })
  complete_where(calls, scheduled, "louiselm")
  MiniTest.expect.equality(calls[2].command, { "br", "show", "louiselm-kpod", "--json" })
  MiniTest.expect.equality(calls[2].options, { text = true, cwd = nvim.fn.getcwd() })
  calls[2].on_exit({
    code = 0,
    signal = 0,
    stdout = '[{"id":"louiselm-kpod","title":"Usage spacing","status":"open","priority":2,"labels":["ui"],"description":"Add blank lines."}]',
    stderr = "",
  })

  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
  MiniTest.expect.equality(#scheduled, 2)
  scheduled[2]()

  local popup = assert(find_buffer("louiselm://beads/louiselm-kpod"))
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(popup, 0, -1, false), {
    "# Usage spacing",
    "",
    "ID: louiselm-kpod",
    "Status: open",
    "Assignee: unassigned",
    "Priority: 2",
    "Labels: ui",
    "",
    "Add blank lines.",
  })
  MiniTest.expect.equality(nvim.api.nvim_get_option_value("modifiable", { buf = popup }), false)
  local close_mapping
  for _, value in ipairs(nvim.api.nvim_buf_get_keymap(popup, "n")) do
    if value.desc == "Close Beads issue" then
      close_mapping = value
      break
    end
  end
  MiniTest.expect.equality(close_mapping ~= nil, true)
end

T["beads"]["renders ownership, related issues and multiline comments from the fetched payload"] = function()
  local buffer = source_buffer({ "louiselm-atrv" }, 0)
  local calls = fake_system()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  assert(Beads.inspect(buffer))
  complete_where(calls, scheduled, "louiselm")
  -- Field shapes observed in br show --json for atrv and da3h, 2026-09-13.
  -- Synthetic contents; preserve multiline comment bodies and both edge kinds.
  local payload = nvim.json.encode({
    {
      id = "louiselm-atrv",
      title = "Issue details",
      status = "in_progress",
      priority = 2,
      assignee = "codex/test-session",
      description = "Read the evidence.",
      dependencies = { { id = "louiselm-parent", title = "Parent", dependency_type = "parent-child" } },
      dependents = { { id = "louiselm-child", title = "Child", dependency_type = "blocks" } },
      comments = {
        {
          author = "codex/test-session",
          created_at = "2026-09-13T12:00:00Z",
          text = "Evidence:\n\n```sh\nbr show atrv\n```",
        },
        { author = "operator", created_at = "2026-09-13T12:01:00Z", text = "Confirmed." },
      },
    },
  })
  -- The main loop may also dispatch unrelated SQLite work during finish().
  local query
  local finish = complete_in_fast_event(function()
    nvim.schedule(function()
      nvim.system({ "sqlite3", "-init", "/dev/null", ":memory:", "SELECT 1;" }, { text = true }, function(result)
        query = result
      end)
    end)
    calls[2].on_exit({ code = 0, signal = 0, stdout = payload, stderr = "" })
  end)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
  finish()
  local commands = nvim.tbl_map(function(call)
    return call.command
  end, calls)
  MiniTest.expect.equality(commands, {
    { "br", "where", "--json" },
    { "br", "show", "louiselm-atrv", "--json" },
  })
  assert(nvim.wait(1000, function()
    return query ~= nil
  end))
  MiniTest.expect.equality({ query.code, query.stdout }, { 0, "1\n" })
  local popup = assert(find_buffer("louiselm://beads/louiselm-atrv"))
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(popup, 0, -1, false), {
    "# Issue details",
    "",
    "ID: louiselm-atrv",
    "Status: in_progress",
    "Assignee: codex/test-session",
    "Priority: 2",
    "Labels: none",
    "",
    "Read the evidence.",
    "",
    "## Dependencies",
    "",
    "- louiselm-parent [parent-child]: Parent",
    "",
    "## Dependents",
    "",
    "- louiselm-child [blocks]: Child",
    "",
    "## Comments",
    "",
    "### codex/test-session — 2026-09-13T12:00:00Z",
    "",
    "Evidence:",
    "",
    "```sh",
    "br show atrv",
    "```",
    "",
    "### operator — 2026-09-13T12:01:00Z",
    "",
    "Confirmed.",
  })
end

T["beads"]["renders explicitly empty details as unassigned without empty sections"] = function()
  local buffer = source_buffer({ "louiselm-atrv" }, 0)
  local calls = fake_system()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  assert(Beads.inspect(buffer))
  complete_where(calls, scheduled, "louiselm")
  calls[2].on_exit({
    code = 0,
    signal = 0,
    stdout = '[{"id":"louiselm-atrv","title":"Unassigned","status":"open","priority":2,"assignee":"","comments":[],"dependencies":[],"dependents":[]}]',
    stderr = "",
  })
  scheduled[2]()
  local popup = assert(find_buffer("louiselm://beads/louiselm-atrv"))
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(popup, 0, -1, false), {
    "# Unassigned",
    "",
    "ID: louiselm-atrv",
    "Status: open",
    "Assignee: unassigned",
    "Priority: 2",
    "Labels: none",
    "",
    "",
  })
end

for _, fields in ipairs({
  { assignee = 42 },
  { comments = "invalid" },
  { comments = { unexpected = "object" } },
  { comments = { false } },
  { comments = { { author = false, created_at = "today", text = "body" } } },
  { comments = { { author = "operator", text = "body" } } },
  { comments = { { author = "operator", created_at = "today", text = {} } } },
  { dependencies = false },
  { dependencies = { unexpected = "object" } },
  { dependencies = { "invalid" } },
  { dependencies = { { id = false, title = "Parent", dependency_type = "blocks" } } },
  { dependencies = { { id = "louiselm-parent", title = {}, dependency_type = "blocks" } } },
  { dependents = { { id = "louiselm-child", title = "Child" } } },
}) do
  T["beads"]["rejects malformed issue details: " .. nvim.json.encode(fields)] = function()
    local buffer = source_buffer({ "louiselm-atrv" }, 0)
    local calls = fake_system()
    local scheduled = {}
    local error_message
    rawset(nvim, "schedule", function(callback)
      scheduled[#scheduled + 1] = callback
    end)
    assert(Beads.inspect(buffer, {
      on_error = function(message)
        error_message = message
      end,
    }))
    complete_where(calls, scheduled, "louiselm")
    local issue = { id = "louiselm-atrv", title = "Issue", status = "open", priority = 2 }
    for key, value in pairs(fields) do
      issue[key] = value
    end
    calls[2].on_exit({ code = 0, signal = 0, stdout = nvim.json.encode({ issue }), stderr = "" })
    scheduled[2]()
    MiniTest.expect.equality(error_message, "br returned malformed issue data")
    MiniTest.expect.equality(find_buffer("louiselm://beads/louiselm-atrv"), nil)
    MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
  end
end

for _, layout in ipairs({
  { name = "short issue", rows = 48, columns = 93, repetitions = 1, fits = true },
  { name = "long paragraph", rows = 48, columns = 93, repetitions = 20, fits = true },
  { name = "small editor", rows = 14, columns = 40, repetitions = 20, fits = false },
}) do
  T["beads"]["sizes readable content within the editor: " .. layout.name] = function()
    local original_rows, original_columns = nvim.o.lines, nvim.o.columns
    local source_window = nvim.api.nvim_get_current_win()
    local original_wrap = nvim.wo[source_window].wrap
    MiniTest.finally(function()
      nvim.o.lines, nvim.o.columns = original_rows, original_columns
      nvim.wo[source_window].wrap = original_wrap
    end)
    nvim.o.lines, nvim.o.columns = layout.rows, layout.columns
    nvim.wo[source_window].wrap = false
    local buffer = source_buffer({ "louiselm-hgmv" }, 0)
    local calls = fake_system()
    local scheduled = {}
    rawset(nvim, "schedule", function(callback)
      scheduled[#scheduled + 1] = callback
    end)
    assert(Beads.inspect(buffer))
    complete_where(calls, scheduled, "louiselm")

    -- Preserve the single-paragraph shape of louiselm-b1sk in the maintainer's
    -- 20260907_1028 screenshot (louiselm-hgmv); no issue prose is needed.
    local description = string.rep("Read the entire issue description. ", layout.repetitions) .. "End."
    local payload = nvim.json.encode({
      { id = "louiselm-hgmv", title = "Readable issue", status = "open", priority = 2, description = description },
    })
    local finish = complete_in_fast_event(function()
      calls[2].on_exit({ code = 0, signal = 0, stdout = payload, stderr = "" })
    end)
    MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
    finish()

    local popup = assert(find_buffer("louiselm://beads/louiselm-hgmv"))
    local window = nvim.api.nvim_get_current_win()
    local config = nvim.api.nvim_win_get_config(window)
    MiniTest.expect.equality(nvim.wo[window].wrap, true)
    MiniTest.expect.equality(nvim.wo[window].linebreak, true)
    MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(popup, -2, -1, false), { description })
    assert(config.row + config.height + 2 <= layout.rows)
    assert(config.col + config.width + 2 <= layout.columns)
    nvim.cmd.redraw()
    MiniTest.expect.equality(nvim.fn.screenpos(window, 9, #description).row > 0, layout.fits)
    if layout.repetitions == 1 then
      MiniTest.expect.equality(nvim.api.nvim_win_get_height(window), 9)
    elseif layout.fits then
      assert(nvim.api.nvim_win_get_height(window) > 9)
    else
      nvim.cmd("normal! G$")
      nvim.cmd.redraw()
      assert(nvim.fn.screenpos(window, 9, #description).row > 0)
    end
  end
end

T["beads"]["uses the Beads workspace prefix for issue lookup"] = function()
  local buffer = source_buffer({ "Fix daa-nk1l today" }, 8)
  local calls = fake_system()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  assert(Beads.inspect(buffer, { cwd = "/home/lotso/code/acp-llm-adapter" }))

  MiniTest.expect.equality(calls[1].command, { "br", "where", "--json" })
  calls[1].on_exit({
    code = 0,
    signal = 0,
    stdout = '{"path":"/home/lotso/code/acp-llm-adapter/.beads","prefix":"daa"}',
    stderr = "",
  })
  scheduled[1]()

  MiniTest.expect.equality(calls[2].command, { "br", "show", "daa-nk1l", "--json" })
  calls[2].on_exit({
    code = 0,
    signal = 0,
    stdout = '[{"id":"daa-nk1l","title":"Upgrade ACP","status":"open","priority":2,"description":"Migrate the protocol."}]',
    stderr = "",
  })
  scheduled[2]()

  MiniTest.expect.equality(find_buffer("louiselm://beads/daa-nk1l") ~= nil, true)
end

T["beads"]["opens an issue whose JSON omits the labels key entirely"] = function()
  -- `br show --json` omits `labels` rather than emitting `[]` when an issue
  -- has none (louiselm-t6j2) -- a missing key must not be treated as malformed.
  local buffer = source_buffer({ "Fix louiselm-kpod today" }, 8)
  local calls = fake_system()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  assert(Beads.inspect(buffer))
  complete_where(calls, scheduled, "louiselm")
  calls[2].on_exit({
    code = 0,
    signal = 0,
    stdout = '[{"id":"louiselm-kpod","title":"Usage spacing","status":"open","priority":2,"description":"Add blank lines."}]',
    stderr = "",
  })
  scheduled[2]()

  local popup = assert(find_buffer("louiselm://beads/louiselm-kpod"))
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(popup, 0, -1, false), {
    "# Usage spacing",
    "",
    "ID: louiselm-kpod",
    "Status: open",
    "Assignee: unassigned",
    "Priority: 2",
    "Labels: none",
    "",
    "Add blank lines.",
  })
end

T["beads"]["opens an issue whose JSON omits the description key entirely (louiselm-kk27)"] = function()
  -- `br show --json` omits `description` rather than emitting `""` when an
  -- issue has none (e.g. a closed fixture) -- a missing key must not be
  -- treated as malformed, mirroring the `labels` handling above.
  local buffer = source_buffer({ "Fix louiselm-qced today" }, 8)
  local calls = fake_system()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  assert(Beads.inspect(buffer))
  complete_where(calls, scheduled, "louiselm")
  calls[2].on_exit({
    code = 0,
    signal = 0,
    stdout = '[{"id":"louiselm-qced","title":"Disposable fixture","status":"closed","priority":4}]',
    stderr = "",
  })
  scheduled[2]()

  local popup = assert(find_buffer("louiselm://beads/louiselm-qced"))
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(popup, 0, -1, false), {
    "# Disposable fixture",
    "",
    "ID: louiselm-qced",
    "Status: closed",
    "Assignee: unassigned",
    "Priority: 4",
    "Labels: none",
    "",
    "",
  })
end

T["beads"]["prompts for a Beads issue ID when the cursor has none"] = function()
  local buffer = source_buffer({ "No issue here" }, 0)
  local calls = fake_system()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  nvim.ui.input = function(options, callback)
    MiniTest.expect.equality(options.prompt, "louiselm Beads issue id: ")
    callback("louiselm-zmab")
  end

  assert(Beads.inspect(buffer))
  complete_where(calls, scheduled, "louiselm")

  MiniTest.expect.equality(calls[2].command, { "br", "show", "louiselm-zmab", "--json" })
end

T["beads"]["prepends the workspace prefix to a bare id typed at the prompt"] = function()
  local buffer = source_buffer({ "No issue here" }, 0)
  local calls = fake_system()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  nvim.ui.input = function(_, callback)
    callback("zmab")
  end

  assert(Beads.inspect(buffer, { cwd = "/home/lotso/code/acp-llm-adapter" }))
  complete_where(calls, scheduled, "daa")

  MiniTest.expect.equality(calls[2].command, { "br", "show", "daa-zmab", "--json" })
end

T["beads"]["prompts instead of guessing when one line contains multiple Beads issue IDs"] = function()
  local buffer = source_buffer({ "Compare louiselm-kpod with louiselm-zmab" }, 10)
  local calls = fake_system()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  nvim.ui.input = function(_, callback)
    callback("louiselm-zmab")
  end

  assert(Beads.inspect(buffer))
  complete_where(calls, scheduled, "louiselm")

  MiniTest.expect.equality(calls[2].command, { "br", "show", "louiselm-zmab", "--json" })
end

T["beads"]["opens the cursor issue directly when the line also contains ordinary hyphenated words (louiselm-04cy)"] = function()
  -- A prefix-agnostic matcher previously counted plain hyphenated English
  -- compounds ("time-travel", "vocabulary-drop") as candidate issue IDs,
  -- inflating the ambiguity count so a line with exactly one real issue ID
  -- still fell back to the manual prompt.
  local buffer = source_buffer({
    "still open is louiselm-f8r1, the same time-travel vocabulary-drop bug",
  }, 14)
  local calls = fake_system()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  nvim.ui.input = function()
    error("must not prompt when the cursor is on the sole real issue ID")
  end

  assert(Beads.inspect(buffer))
  complete_where(calls, scheduled, "louiselm")

  MiniTest.expect.equality(calls[2].command, { "br", "show", "louiselm-f8r1", "--json" })
end

T["beads"]["opens the local issue when the cursor is on a bare suffix with no prefix"] = function()
  local buffer = source_buffer({ "look at 04cy please" }, 9)
  local calls = fake_system()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  nvim.ui.input = function()
    error("must not prompt when a bare-suffix guess resolves")
  end

  assert(Beads.inspect(buffer))
  complete_where(calls, scheduled, "louiselm")

  MiniTest.expect.equality(calls[2].command, { "br", "show", "louiselm-04cy", "--json" })
  calls[2].on_exit({
    code = 0,
    signal = 0,
    stdout = '[{"id":"louiselm-04cy","title":"Bare suffix","status":"open","priority":2,"description":"desc"}]',
    stderr = "",
  })
  scheduled[2]()

  MiniTest.expect.equality(find_buffer("louiselm://beads/louiselm-04cy") ~= nil, true)
end

T["beads"]["falls back to the manual prompt when a bare-suffix guess does not resolve"] = function()
  local buffer = source_buffer({ "look at nope please" }, 9)
  local calls = fake_system()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  local prompted
  nvim.ui.input = function(options, callback)
    prompted = options.prompt
    callback("louiselm-zmab")
  end

  assert(Beads.inspect(buffer))
  complete_where(calls, scheduled, "louiselm")

  MiniTest.expect.equality(calls[2].command, { "br", "show", "louiselm-nope", "--json" })
  calls[2].on_exit({
    code = 3,
    signal = 0,
    stdout = "",
    stderr = cli_error("ISSUE_NOT_FOUND", "Issue not found: louiselm-nope"),
  })
  scheduled[2]()

  MiniTest.expect.equality(prompted, "louiselm Beads issue id: ")
  MiniTest.expect.equality(calls[3].command, { "br", "show", "louiselm-zmab", "--json" })
end

for _, entry in ipairs({ "bare cursor", "prefixed cursor", "manual prompt" }) do
  T["beads"]["opens the canonical slugged issue from a short reference: " .. entry] = function()
    local line = entry == "bare cursor" and "w1ez" or "louiselm-w1ez"
    local buffer = source_buffer({ entry == "manual prompt" and "" or line }, 0)
    local calls = fake_system()
    local scheduled = {}
    local errors = {}
    local prompts = 0
    rawset(nvim, "schedule", function(callback)
      scheduled[#scheduled + 1] = callback
    end)
    nvim.ui.input = function(_, callback)
      prompts = prompts + 1
      if entry == "manual prompt" and prompts == 1 then
        callback("w1ez")
      end
    end

    assert(Beads.inspect(buffer, {
      on_error = function(message)
        errors[#errors + 1] = message
      end,
    }))
    complete_where(calls, scheduled, "louiselm")
    MiniTest.expect.equality(calls[2].command, { "br", "show", "louiselm-w1ez", "--json" })

    -- Captured from br 0.5.10 `show louiselm-w1ez --json`, 2026-09-06,
    -- codex/01a07709-0512-7a31-a9ec-9770ffa13fba (louiselm-6dpl).
    -- Omit unconsumed fields; preserve the requested/resolved ID difference.
    local finish = complete_in_fast_event(function()
      calls[2].on_exit({
        code = 0,
        signal = 0,
        stdout = '[{"id":"louiselm-relay-failure-terminal-receipt-w1ez","title":"Record a causal terminal receipt for relay failure","status":"in_progress","priority":2,"labels":["rust","security"]}]',
        stderr = "",
      })
    end)
    MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
    finish()

    MiniTest.expect.equality(errors, {})
    MiniTest.expect.equality(prompts, entry == "manual prompt" and 1 or 0)
    local popup = assert(find_buffer("louiselm://beads/louiselm-relay-failure-terminal-receipt-w1ez"))
    MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), popup)
    MiniTest.expect.equality(
      nvim.api.nvim_buf_get_lines(popup, 2, 3, false),
      { "ID: louiselm-relay-failure-terminal-receipt-w1ez" }
    )
  end
end

for _, returned_id in ipairs({
  "louiselm-unrelated-abcd",
  "foreign-relay-w1ez",
  "louiselm-relay-aw1ez",
  "louiselm-relay-w1ez1",
  "louiselm-relay-w1ez.1",
}) do
  T["beads"]["rejects an unrelated canonical issue: " .. returned_id] = function()
    local buffer = source_buffer({ "louiselm-w1ez" }, 0)
    local calls = fake_system()
    local scheduled = {}
    local error_message
    rawset(nvim, "schedule", function(callback)
      scheduled[#scheduled + 1] = callback
    end)

    assert(Beads.inspect(buffer, {
      on_error = function(message)
        error_message = message
      end,
    }))
    complete_where(calls, scheduled, "louiselm")
    calls[2].on_exit({
      code = 0,
      signal = 0,
      stdout = nvim.json.encode({ { id = returned_id, title = "Unrelated", status = "open", priority = 2 } }),
      stderr = "",
    })
    scheduled[2]()

    MiniTest.expect.equality(error_message, "br returned malformed issue data")
    MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
    MiniTest.expect.equality(find_buffer("louiselm://beads/" .. returned_id), nil)
  end
end

T["beads"]["ignores a resolved short reference queued before chat disposal"] = function()
  local buffer = source_buffer({ "louiselm-w1ez" }, 0)
  local calls = fake_system()
  local scheduled = {}
  local active = true
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  assert(Beads.inspect(buffer, {
    is_active = function()
      return active
    end,
  }))
  complete_where(calls, scheduled, "louiselm")
  calls[2].on_exit({
    code = 0,
    signal = 0,
    stdout = '[{"id":"louiselm-relay-failure-terminal-receipt-w1ez","title":"Relay failure","status":"in_progress","priority":2}]',
    stderr = "",
  })
  active = false
  scheduled[2]()

  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
  MiniTest.expect.equality(find_buffer("louiselm://beads/louiselm-relay-failure-terminal-receipt-w1ez"), nil)
end

T["beads"]["does not guess a bare suffix for a token that is already a full prefixed ID"] = function()
  -- Ambiguous multi-ID lines must keep prompting, not silently retry the
  -- cursor's own full ID as if it were a bare suffix (which would double it
  -- into "<prefix>-<prefix>-<suffix>").
  local buffer = source_buffer({ "Compare louiselm-kpod with louiselm-zmab" }, 10)
  local calls = fake_system()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  nvim.ui.input = function(_, callback)
    callback("louiselm-zmab")
  end

  assert(Beads.inspect(buffer))
  complete_where(calls, scheduled, "louiselm")

  MiniTest.expect.equality(calls[2].command, { "br", "show", "louiselm-zmab", "--json" })
end

T["beads"]["sweeps configured sibling workspaces for a foreign-prefixed cursor ID"] = function()
  local buffer = source_buffer({ "see codex-acp-a1b2 for details" }, 5)
  local calls = fake_system()
  fake_glob({ "/home/lotso/code/codex-acp/.beads/beads.db", "/home/lotso/code/other/.beads/beads.db" })
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  nvim.ui.input = function()
    error("must not prompt when a sibling resolves the ID")
  end

  assert(Beads.inspect(buffer, { sibling_roots = { "~/code" } }))
  complete_where(calls, scheduled, "louiselm")

  MiniTest.expect.equality(
    calls[2].command,
    { "br", "--db", "/home/lotso/code/codex-acp/.beads/beads.db", "show", "codex-acp-a1b2", "--json" }
  )
  calls[2].on_exit({
    code = 3,
    signal = 0,
    stdout = "",
    stderr = cli_error("ISSUE_NOT_FOUND", "Issue not found: codex-acp-a1b2"),
  })
  scheduled[2]()

  MiniTest.expect.equality(
    calls[3].command,
    { "br", "--db", "/home/lotso/code/other/.beads/beads.db", "show", "codex-acp-a1b2", "--json" }
  )
  calls[3].on_exit({
    code = 0,
    signal = 0,
    stdout = '[{"id":"codex-acp-a1b2","title":"Cross repo","status":"open","priority":2,"description":"desc"}]',
    stderr = "",
  })
  scheduled[3]()

  MiniTest.expect.equality(find_buffer("louiselm://beads/codex-acp-a1b2") ~= nil, true)
end

T["beads"]["falls back to the manual prompt when no sibling resolves the foreign ID"] = function()
  local buffer = source_buffer({ "see codex-acp-a1b2 for details" }, 5)
  local calls = fake_system()
  fake_glob({ "/home/lotso/code/codex-acp/.beads/beads.db" })
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  local prompted
  nvim.ui.input = function(options, callback)
    prompted = options.prompt
    callback("louiselm-zmab")
  end

  assert(Beads.inspect(buffer, { sibling_roots = { "~/code" } }))
  complete_where(calls, scheduled, "louiselm")

  MiniTest.expect.equality(
    calls[2].command,
    { "br", "--db", "/home/lotso/code/codex-acp/.beads/beads.db", "show", "codex-acp-a1b2", "--json" }
  )
  calls[2].on_exit({
    code = 3,
    signal = 0,
    stdout = "",
    stderr = cli_error("ISSUE_NOT_FOUND", "Issue not found: codex-acp-a1b2"),
  })
  scheduled[2]()

  MiniTest.expect.equality(prompted, "louiselm Beads issue id: ")
  MiniTest.expect.equality(calls[3].command, { "br", "show", "louiselm-zmab", "--json" })
end

T["beads"]["does not sweep siblings when sibling_roots is unset"] = function()
  local buffer = source_buffer({ "see codex-acp-a1b2 for details" }, 5)
  local calls = fake_system()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  nvim.ui.input = function(_, callback)
    callback("louiselm-zmab")
  end

  assert(Beads.inspect(buffer))
  complete_where(calls, scheduled, "louiselm")

  MiniTest.expect.equality(#calls, 2)
  MiniTest.expect.equality(calls[2].command, { "br", "show", "louiselm-zmab", "--json" })
end

T["beads"]["rejects an invalid prompted ID without starting br"] = function()
  local buffer = source_buffer({ "No issue here" }, 0)
  local calls = fake_system()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  local error_message
  nvim.ui.input = function(_, callback)
    callback("codex/session-123")
  end

  assert(Beads.inspect(buffer, {
    on_error = function(message)
      error_message = message
    end,
  }))
  complete_where(calls, scheduled, "louiselm")

  MiniTest.expect.equality(#calls, 1)
  MiniTest.expect.equality(error_message, "Beads issue id must start with louiselm-")
end

T["beads"]["reports when br is unavailable without starting a lookup"] = function()
  local buffer = source_buffer({ "Fix louiselm-kpod today" }, 8)
  local calls = fake_system()
  local error_message
  nvim.fn.executable = function()
    return 0
  end

  local started, inspect_error = Beads.inspect(buffer, {
    on_error = function(message)
      error_message = message
    end,
  })

  MiniTest.expect.equality(started, false)
  MiniTest.expect.equality(inspect_error, "br is not available")
  MiniTest.expect.equality(#calls, 0)
  MiniTest.expect.equality(error_message, nil)
end

T["beads"]["reports malformed br JSON without opening a popup"] = function()
  local buffer = source_buffer({ "Fix louiselm-kpod today" }, 8)
  local calls = fake_system()
  local scheduled = {}
  local error_message
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  assert(Beads.inspect(buffer, {
    on_error = function(message)
      error_message = message
    end,
  }))
  complete_where(calls, scheduled, "louiselm")
  calls[2].on_exit({ code = 0, signal = 0, stdout = "not json", stderr = "" })
  scheduled[2]()

  MiniTest.expect.equality(error_message, "br returned malformed issue data")
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
end

T["beads"]["reports a structured missing issue without opening a popup"] = function()
  local buffer = source_buffer({ "Fix louiselm-kpod today" }, 8)
  local calls = fake_system()
  local scheduled = {}
  local error_message
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  assert(Beads.inspect(buffer, {
    on_error = function(message)
      error_message = message
    end,
  }))
  complete_where(calls, scheduled, "louiselm")
  -- Envelope observed from installed br 0.7.4 on 2026-10-13; synthetic ID.
  calls[2].on_exit({
    code = 3,
    signal = 0,
    stdout = "",
    stderr = cli_error("ISSUE_NOT_FOUND", "Issue not found: louiselm-kpod"),
  })
  scheduled[2]()

  MiniTest.expect.equality(error_message, "Beads issue not found: louiselm-kpod")
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
end

-- DATABASE_ERROR and message observed in louiselm-j5meh on 2026-09-15,
-- codex/01a0a4c3-d513-7363-acd2-ce29762dfa73, br 0.6.0, source ee86142.
-- No captured callback ordering was recorded; the timer models vim.system's
-- fast-event completion contract. Error envelope matches installed br 0.7.4.
local recovery_error = cli_error("DATABASE_ERROR", "Database error: database is busy (recovery in progress)")
local recovery_message =
  "Beads database is busy (recovery in progress); retry after recovery finishes. If it persists, run br doctor in this workspace."

for _, entry in ipairs({ "prefixed cursor", "bare cursor", "manual prompt", "sibling", "workspace" }) do
  for _, disposed in ipairs({ false, true }) do
    T["beads"]["preserves scheduled database recovery failures: " .. entry .. (disposed and " disposed" or " active")] = function()
      local line = "louiselm-dtwil"
      if entry == "bare cursor" then
        line = "dtwil"
      elseif entry == "manual prompt" then
        line = ""
      elseif entry == "sibling" then
        line = "foreign-dtwil"
      end
      local buffer = source_buffer({ line }, 0)
      local calls = fake_system()
      fake_glob({ "/tmp/sibling/.beads/beads.db" })
      local scheduled, errors = {}, {}
      local active, prompts = true, 0
      rawset(nvim, "schedule", function(callback)
        scheduled[#scheduled + 1] = callback
      end)
      nvim.ui.input = function(_, callback)
        prompts = prompts + 1
        callback("louiselm-dtwil")
      end
      assert(Beads.inspect(buffer, {
        sibling_roots = entry == "sibling" and { "/tmp" } or nil,
        is_active = function()
          return active
        end,
        on_error = function(message)
          assert(not nvim.in_fast_event())
          errors[#errors + 1] = message
        end,
      }))
      if entry ~= "workspace" then
        complete_where(calls, scheduled, "louiselm")
      end
      local lookup_index = #calls
      local finish = complete_in_fast_event(function()
        calls[lookup_index].on_exit({ code = 1, signal = 0, stdout = "", stderr = recovery_error })
      end)
      MiniTest.expect.equality(errors, {})
      MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
      active = not disposed
      finish()

      MiniTest.expect.equality(errors, disposed and {} or { recovery_message })
      MiniTest.expect.equality(prompts, entry == "manual prompt" and 1 or 0)
      MiniTest.expect.equality(#calls, lookup_index)
      MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
    end
  end
end

local process_message = "br failed (exit code 1); run br doctor in this workspace for details."
for _, failure in ipairs({
  { name = "raw stderr", stderr = "SENSITIVE\nnot found\27[31m", message = process_message },
  { name = "absent stderr", message = process_message },
  { name = "nonstring stderr", stderr = false, message = process_message },
  { name = "invalid JSON", stderr = "{SENSITIVE", message = process_message },
  {
    name = "array envelope",
    stderr = '[{"error":{"code":"DATABASE_ERROR","message":"SENSITIVE"}}]',
    message = process_message,
  },
  { name = "invalid error record", stderr = '{"error":"SENSITIVE"}', message = process_message },
  { name = "missing message", stderr = '{"error":{"code":"ISSUE_NOT_FOUND"}}', message = process_message },
  {
    name = "invalid message",
    stderr = '{"error":{"code":"DATABASE_ERROR","message":false}}',
    message = process_message,
  },
  { name = "invalid code", stderr = '{"error":{"code":{},"message":"SENSITIVE"}}', message = process_message },
  { name = "unknown code", stderr = cli_error("SENSITIVE", "SENSITIVE"), message = process_message },
  { name = "trailing raw stderr", stderr = recovery_error .. "\nSENSITIVE", message = process_message },
  {
    name = "oversized structured stderr",
    stderr = cli_error("DATABASE_ERROR", string.rep("SENSITIVE", 1024)),
    message = process_message,
  },
  {
    name = "database details and hints",
    stderr = nvim.json.encode({
      error = { code = "DATABASE_ERROR", message = "SENSITIVE", hint = "SENSITIVE", context = { path = "SENSITIVE" } },
    }),
    message = "Beads database error; run br doctor in this workspace for details.",
  },
  { name = "error-shaped stdout", stdout = recovery_error, stderr = "SENSITIVE", message = process_message },
  {
    name = "terminated process",
    signal = 15,
    stderr = recovery_error,
    message = "br was terminated (signal 15); retry the lookup.",
  },
  {
    name = "terminated process with issue output",
    code = 0,
    signal = 15,
    stdout = '[{"id":"louiselm-dtwil","title":"Issue","status":"open","priority":2}]',
    message = "br was terminated (signal 15); retry the lookup.",
  },
}) do
  T["beads"]["reports a bounded safe CLI failure: " .. failure.name] = function()
    local buffer = source_buffer({ "louiselm-dtwil" }, 0)
    local calls = fake_system()
    local scheduled, errors = {}, {}
    rawset(nvim, "schedule", function(callback)
      scheduled[#scheduled + 1] = callback
    end)
    assert(Beads.inspect(buffer, {
      on_error = function(message)
        errors[#errors + 1] = message
      end,
    }))
    complete_where(calls, scheduled, "louiselm")
    calls[2].on_exit({
      code = failure.code or 1,
      signal = failure.signal or 0,
      stdout = failure.stdout or "",
      stderr = failure.stderr,
    })
    MiniTest.expect.equality(errors, {})
    scheduled[2]()

    MiniTest.expect.equality(errors, { failure.message })
    assert(#errors[1] < 200)
    MiniTest.expect.equality(find_buffer("louiselm://beads/louiselm-dtwil"), nil)
    MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
  end
end

T["beads"]["continues sibling lookup after database failure and opens only the exact selected issue"] = function()
  local buffer = source_buffer({ "foreign-dtwil" }, 0)
  local calls = fake_system()
  local db_paths = { "/tmp/first/.beads/beads.db", "/tmp/second/.beads/beads.db", "/tmp/third/.beads/beads.db" }
  fake_glob(db_paths)
  local scheduled, errors = {}, {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  nvim.ui.input = function()
    error("must not prompt when a later sibling resolves the exact issue")
  end
  assert(Beads.inspect(buffer, {
    sibling_roots = { "/tmp" },
    on_error = function(message)
      errors[#errors + 1] = message
    end,
  }))
  complete_where(calls, scheduled, "louiselm")
  for index, id in ipairs({ "", "foreign-unrelated-dtwil", "foreign-dtwil" }) do
    local call_index = index + 1
    MiniTest.expect.equality(
      calls[call_index].command,
      { "br", "--db", db_paths[index], "show", "foreign-dtwil", "--json" }
    )
    calls[call_index].on_exit({
      code = index == 1 and 1 or 0,
      signal = 0,
      stdout = index == 1 and ""
        or nvim.json.encode({ { id = id, title = "Selected", status = "open", priority = 2 } }),
      stderr = index == 1 and recovery_error or "",
    })
    scheduled[call_index]()
  end
  MiniTest.expect.equality(errors, {})
  MiniTest.expect.equality(#calls, 4)
  MiniTest.expect.equality(find_buffer("louiselm://beads/foreign-unrelated-dtwil"), nil)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), assert(find_buffer("louiselm://beads/foreign-dtwil")))
end

return T
