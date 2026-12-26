local MiniTest = require("mini.test")
local Session = require("louiselm.session")
local Chat = require("louiselm.ui.chat")
local Transcript = require("louiselm.session.transcript")

---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set({ parametrize = { { false }, { true } } })

T["live and loaded tools share structured results, labels and theme icons"] = function(replay)
  local directory = nvim.fn.tempname()
  local api = assert(Session.new({
    mock = {
      provider = "test-service",
      command = nvim.v.progpath,
      args = {
        "--headless",
        "--noplugin",
        "-u",
        "tests/mock/init.lua",
        "-c",
        "luafile tests/fixtures/tool_outcomes.lua",
      },
    },
  }, nil, { usage_directory = directory }))
  MiniTest.finally(function()
    assert(api:dispose())
    local settled, failure = false, nil
    api:flush_recording(function(err)
      settled, failure = true, err
    end)
    assert(nvim.wait(6000, function()
      return settled
    end))
    assert(failure == nil, failure and failure.message)
    nvim.fn.delete(directory, "rf")
  end)
  local chat = assert(Chat.new(api))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local events, asked, stop = {}, 0, nil
  local options = {
    on_event = function(event)
      if event.type == "tool_call_finished" then
        events[event.data.toolCallId] = event
      elseif event.type == "permission_requested" then
        asked = asked + 1
      elseif event.type == "turn_done" then
        stop = event.data.stopReason
      end
    end,
  }
  local session = replay and assert(api:load_session("mock", "previous", options))
    or assert(api:create_session("mock", options))
  assert(chat:attach(session))
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready"
  end))
  if not replay then
    assert(session:prompt("example"))
    assert(nvim.wait(6000, function()
      return stop ~= nil
    end))
    MiniTest.expect.equality(stop, "end_turn")
  end
  local buffer = chat:buffer()
  local function rows()
    return nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)
  end
  assert(nvim.wait(6000, function()
    return table.concat(rows(), "\n"):find("auto  Denied", 1, true) ~= nil
  end))
  MiniTest.expect.equality({ asked, session:inspect().status, events.a.data.status }, { 0, "ready", "failed" })
  local history
  session:read_history({ before = 0, limit = 20, revision = 0 }, function(page)
    history = page
  end)
  assert(nvim.wait(1000, function()
    return history ~= nil
  end))
  if not replay then
    local flushed = false
    api:flush_recording(function(err)
      assert(not err)
      flushed = true
    end)
    assert(nvim.wait(6000, function()
      return flushed
    end))
    local result = nvim
      .system({
        "sqlite3",
        directory .. "/turns.sqlite3",
        "SELECT json_extract(data,'$.outcome') FROM turn_events WHERE kind='outcome'",
      }, { text = true })
      :wait()
    MiniTest.expect.equality({ result.code, result.stdout }, { 0, "completed\n" })
  end
  local results = {
    a = { outcome = "denied", reason = "permission_rule", executed = false },
    b = { outcome = "failed", reason = "exit", exit_code = 1, executed = true },
    c = { outcome = "cancelled" },
    d = { outcome = "completed", reason = "exit", exit_code = 0, executed = true },
    i = { outcome = "completed", reason = "exit", exit_code = 7, executed = true },
    e = { outcome = "failed" },
    f = { outcome = "failed" },
    g = { outcome = "denied", reason = "user_rejected", executed = false },
    h = { outcome = "denied", reason = "auto_mode", executed = false },
  }
  local seen = {}
  for _, entry in ipairs(history.entries) do
    if entry.kind == "tool" then
      MiniTest.expect.equality(entry.status, results[entry.id].outcome)
      MiniTest.expect.equality(entry.tool_result, results[entry.id])
      seen[entry.id] = events[entry.id].tool_result
    end
  end
  MiniTest.expect.equality(seen, results)
  local text = table.concat(rows(), "\n")
  for _, expected in ipairs({
    "Bash: rm -rf …  Denied · Safety rule",
    "Bash: npm test  Failed · Exit 1",
    "Bash: npm run build  Cancelled",
    "Completed Bash: git status",
    "check  Completed · Exit 7",
    "unknown  Failed",
    "malformed  Failed",
    "rejected  Denied · Permission rejected",
    "auto  Denied · Check path ",
  }) do
    assert(text:find(expected, 1, true), text)
  end
  MiniTest.expect.equality(text:find(string.rep("x", 100), 1, true), nil)
  local explanation = assert(text:match("auto  Denied · ([^\n]+)"))
  assert(#explanation <= 80 and explanation:sub(-3) == "…" and not explanation:find("%c"), explanation)
  assert(not text:find("Exit 0", 1, true))
  assert(not text:find("```", 1, true))
  local icons = {}
  for _, mark in ipairs(nvim.api.nvim_buf_get_extmarks(buffer, -1, 0, -1, { details = true })) do
    local chunks = mark[4].virt_text
    if mark[4].conceal and rows()[mark[2] + 1] == "    Completed Bash: git status" then
      MiniTest.expect.equality(mark[3], 4)
      icons["git status"] = { mark[4].conceal .. " ", mark[4].hl_group }
    elseif chunks and mark[4].virt_text_pos == "inline" then
      local title = rows()[mark[2] + 1]:match("^    Bash: (.-)  ")
      if title then
        MiniTest.expect.equality(mark[3], 4)
        icons[title] = chunks[1]
      end
    end
  end
  MiniTest.expect.equality(icons, {
    ["rm -rf …"] = { "⊘ ", "DiagnosticWarn" },
    ["npm test"] = { "✗ ", "DiagnosticError" },
    ["npm run build"] = { "■ ", "Comment" },
    ["git status"] = { "✓ ", "DiagnosticOk" },
  })
  for _, render in ipairs({ Transcript.render, Transcript.render_handoff }) do
    local exported = render(session.transcript:snapshot(), session:inspect())
    assert(exported:find("**git status** — completed", 1, true), exported)
    assert(exported:find("**rm -rf …** — denied", 1, true), exported)
  end
  for line, row in ipairs(rows()) do
    if row:find("Bash: rm -rf …", 1, true) then
      nvim.api.nvim_win_set_cursor(0, { line, 0 })
    end
  end
  assert(chat:inspect_tool())
  local inspector = table.concat(nvim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  for _, expected in ipairs({ "Denied", "```", "Safety rule", 'status = "failed"' }) do
    assert(inspector:find(expected, 1, true), inspector)
  end
end

return T
