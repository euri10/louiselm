local MiniTest = require("mini.test")
local Command = require("louiselm.ui.chat.command")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local api = nvim.api
local T = MiniTest.new_set()

local function pane(name)
  for _, win in ipairs(api.nvim_list_wins()) do
    local buf = api.nvim_win_get_buf(win)
    if nvim.bo[buf].filetype == "louiselm_recall_" .. name then
      return buf, win
    end
  end
end

local function text(name)
  local buf = pane(name)
  return buf and table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n") or ""
end

local function await(name, fragment)
  assert(
    nvim.wait(5000, function()
      return text(name):find(fragment, 1, true) ~= nil
    end, 5),
    name .. " missing " .. fragment .. " in " .. text(name) .. " / " .. text("results")
  )
end

local function key(lhs)
  -- The picker's pending :startinsert can run after the mapping. With "x!"
  -- Neovim would wait for more input before this test can send the next key.
  api.nvim_feedkeys(api.nvim_replace_termcodes(lhs, true, false, true), "mx", false)
end

local function type_query(query)
  api.nvim_buf_set_lines(assert(pane("search")), 0, -1, false, { query })
end

local function page(rows, state)
  return { schema_version = 1, generation = 1, mode = "keyword", coverage = { state = state or "indexed" }, rows = rows }
end

local function hit(n, session, snippet)
  local id = "acp:" .. (session or "demo")
  return {
    session_id = id,
    event_id = id .. ":" .. n,
    agent = "mock",
    project = "/demo",
    time_ms = 1767323045000,
    snippet = snippet or "find violet",
  }
end

-- Recall keeps one winner per Session. Reuse the synthetic proxy's connection,
-- prompt and end-turn frames, with shorter matching messages ranking first.
local function proxy(root, messages, last)
  local sample = "usage-cli/transcript/tests/proxy/"
  local connection = nvim.fn.readfile(sample .. "connections/example.jsonl")
  local log = nvim.fn.readfile(sample .. "sessions/demo/log.jsonl")
  local function session(id, bodies)
    local dir = root .. "/sessions/" .. id
    assert(nvim.fn.mkdir(dir, "p", 448) == 1)
    local binding = nvim.json.decode(connection[#connection])
    binding.session_id, binding.payload.sessionId = id, id
    connection[#connection] = nvim.json.encode(binding)
    assert(nvim.fn.writefile(connection, root .. "/connections/" .. id .. ".jsonl") == 0)
    local prompt, reply = nvim.json.decode(log[2]), nvim.json.decode(log[#log])
    prompt.session_id, prompt.payload.params.sessionId, reply.session_id = id, id, id
    local rows = {}
    for i, body in ipairs(bodies) do
      prompt.payload.id, reply.payload.id = i + 2, i + 2
      prompt.payload.params.prompt[1].text = body
      rows[#rows + 1] = nvim.json.encode(prompt)
      rows[#rows + 1] = nvim.json.encode(reply)
    end
    assert(nvim.fn.writefile(rows, dir .. "/log.jsonl") == 0)
  end
  assert(nvim.fn.mkdir(root .. "/connections", "p", 448) == 1)
  session("first", { "find violet" })
  session("demo", messages)
  session("last", { last })
end

-- With LOUISELM_TEST_RECALL the layout/selection case runs the isolated CLI.
local function fixture(layout, fail_load)
  local root, path, width = nvim.fn.tempname(), nvim.env.PATH, nvim.o.columns
  local original = api.nvim_get_current_buf()
  assert(nvim.fn.mkdir(root, "p", 448) == 1)
  MiniTest.finally(function()
    nvim.env.PATH = path
    Command.configure(nil)
    Command.register()
    if api.nvim_buf_is_valid(original) then
      api.nvim_set_current_buf(original)
    end
    nvim.o.columns = width
    nvim.fn.delete(root, "rf")
  end)
  local function save(name, value)
    assert(nvim.fn.writefile({ nvim.json.encode(value) }, root .. "/" .. name) == 0)
  end
  local bin = root .. "/louiselm-recall"
  local script = { "#!/bin/sh", 'cd "$(dirname "$0")" || exit 3', 'echo "$*" >> calls' }
  local messages = { "find violet", "look", "list", "violet", "report", "violet found" }
  local last = "another longer message about violet"
  if layout then
    messages = { "find violet in the list", "look", "list", "choose this violet", "report", "violet found in report" }
    -- The default show page holds 20 events.
    for i = 7, 20 do
      messages[i] = "follow up " .. i
    end
    messages[21] = "end of transcript"
  end
  if layout and nvim.env.LOUISELM_TEST_RECALL then
    local executable = nvim.env.LOUISELM_TEST_RECALL
    proxy(root .. "/proxy", messages, last)
    local result = nvim
      .system({ executable, "index", "--source", "acp=" .. root .. "/proxy" }, { clear_env = true, env = { HOME = root } })
      :wait()
    assert(result.code == 0, result.stderr)
    script[#script + 1] = 'exec env -i HOME="$PWD" ' .. nvim.fn.shellescape(executable) .. ' "$@"'
  else
    local responses = [[case "$1" in
      search) case "$*" in
        *"--mode keyword"*) cat search ;;
        *held)
          trap 'echo stopped >> stopped; exit 0' TERM
          echo pending >> pending
          while [ -e pending ] && [ ! -e release ]; do sleep 0.02; done
          cat hybrid ;;
        *failed) exit 3 ;;
        *other) cat fallback ;;
        *) cat search ;;
      esac ;;
      show) case "$*" in
        *--cursor*) cat next ;;
        *) cat "$2" ;;
      esac ;;
      *) exit 2 ;;
    esac]]
    nvim.list_extend(script, nvim.split(responses, "\n"))
    if layout then
      save("search", page({ hit(1, "first"), hit(4, "demo", messages[4]), hit(1, "last", last) }))
      save(
        "acp:first:1",
        page({ { session_id = "acp:first", event_id = "acp:first:1", kind = "user", text = "find violet" } })
      )
    else
      save("search", page({ hit(1), hit(4), hit(6) }))
    end
    local fallback = page({ hit(1) })
    fallback.fallback = "model_unavailable"
    save("fallback", fallback)
    local events = {}
    for i, body in ipairs(messages) do
      events[i] = { session_id = "acp:demo", event_id = hit(i).event_id, kind = "user", text = body }
    end
    save("acp:demo:1", page(nvim.list_slice(events, 1, 3)))
    save("acp:demo:4", page(nvim.list_slice(events, 2, 6)))
    local first = page(nvim.list_slice(events, 1, 3))
    first.next_cursor = "second"
    save("session", first)
    save("next", page(nvim.list_slice(events, 4)))
  end
  assert(nvim.fn.writefile(script, bin) == 0)
  assert(nvim.fn.setfperm(bin, "rwx------") == 1)
  nvim.env.PATH = root .. ":" .. path
  local options = fail_load == nil and "{}"
    or "{ listed_sessions = { 'newer', 'demo' }, replay_user_message = 'resumed demo', fail_session_load = "
      .. tostring(fail_load)
      .. " }"
  Command.configure({
    agents = {
      mock = {
        provider = "test",
        command = nvim.v.progpath,
        args = {
          "--headless",
          "--noplugin",
          "-i",
          "NONE",
          "-u",
          nvim.fn.getcwd() .. "/tests/mock/init.lua",
          "-c",
          "lua require('louiselm.dev.mock_agent').run(" .. options .. ")",
        },
      },
    },
  })
  Command.register()
  return save, root
end

T["native search debounces edits, reflows and reads a selected event across pages"] = function()
  local _, root = fixture(true)
  nvim.o.columns = 156
  nvim.cmd("LouiselmRecall")
  type_query("vio")
  nvim.wait(25)
  type_query("violet")
  await("preview", "find violet")
  await("results", "/demo")
  await("results", "2026-01-02")
  await("status", "3 hits")
  await("status", "Keywords only")
  local function initial_calls()
    return nvim.tbl_filter(function(line)
      return not line:find("--mode hybrid", 1, true)
    end, nvim.fn.readfile(root .. "/calls"))
  end
  local calls = initial_calls()
  assert(#calls == 2 and calls[1]:match("violet$"))
  local function pos(name)
    local _, win = pane(name)
    return api.nvim_win_get_position(win)
  end
  assert(pos("search")[1] < pos("results")[1] and pos("results")[2] < pos("preview")[2])
  nvim.o.columns = 78
  api.nvim_exec_autocmds("VimResized", {})
  assert(pos("results")[1] < pos("preview")[1] and pos("preview")[1] < pos("status")[1])
  key("<C-n>")
  await("preview", "violet found")
  assert(text("preview"):find("look") and not text("preview"):find("find violet"))
  assert(initial_calls()[3]:find("show acp:demo:4 --around 2", 1, true))
  local preview = assert(pane("preview"))
  local marks =
    api.nvim_buf_get_extmarks(preview, api.nvim_get_namespaces()["louiselm.recall"], 0, -1, { details = true })
  assert(#marks == 1 and marks[1][2] == 2 and marks[1][4].hl_group == "Visual")
  key("<CR>")
  await("transcript", "violet found")
  await("transcript", "find violet in the list")
  local calls_after_enter = initial_calls()
  assert(calls_after_enter[4]:match("^show session acp:demo ") and calls_after_enter[5]:find("--cursor", 1, true))
  await("transcript", "end of transcript")
  assert(nvim.bo.readonly and not nvim.bo.modifiable and not nvim.bo.swapfile)
  assert(api.nvim_get_current_line():find("violet") and not api.nvim_get_current_line():find("found"))
  assert(not pane("search"))
end

local function pick(action)
  nvim.cmd("LouiselmRecall")
  type_query("violet")
  await("results", "mock")
  await("preview", "find violet")
  key(action)
end

T["Ctrl-R recovers from a later page, Enter reads even when live, Ctrl-R reuses the live view"] = function()
  fixture(false, false)
  pick("<C-r>")
  assert(nvim.wait(5000, function()
    return require("louiselm.session").identity("demo") == "mock/demo"
      and table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find("resumed demo") ~= nil
  end, 5))
  local live = api.nvim_get_current_buf()
  pick("<CR>")
  await("transcript", "find violet")
  assert(nvim.bo.readonly and api.nvim_get_current_buf() ~= live)
  pick("<C-r>")
  assert(api.nvim_get_current_buf() == live)
  assert(require("louiselm.session").identity("demo") == "mock/demo")
end

T["Ctrl-R explains failed recovery and opens the read-only transcript"] = function()
  fixture(false, true)
  pick("<C-r>")
  await("transcript", "Recovery failed")
  await("transcript", "violet found")
  assert(nvim.bo.readonly and api.nvim_get_current_line():find("find violet"))
end

T["Ctrl-R explains unavailable recovery"] = function()
  fixture(false)
  pick("<C-r>")
  await("transcript", "No matching")
  await("transcript", "violet found")
  assert(nvim.bo.readonly and api.nvim_get_current_line():find("find violet"))
end

T["empty coverage, fallback, missing index and invalid replies stay visible"] = function()
  local save = fixture(false)
  nvim.cmd("LouiselmRecall")
  local current = page({})
  current.fallback = "model_not_installed"
  save("search", current)
  type_query("absent")
  await("results", "No matches")
  await("status", "0 hits")
  await("status", "Model not installed")
  current.coverage.state = "partial"
  current.fallback = { reason = "embeddings_partial", percent = 62 }
  save("search", current)
  type_query("partial")
  await("results", "Recent Sessions may be missing")
  await("status", "Index stale")
  await("status", "Embeddings 62% current")
  current.coverage.state = "stale"
  save("search", current)
  type_query("stale")
  await("status", "Index stale ·")
  assert(not text("results"):find("No matches"))
  save("search", page({}, "not_indexed"))
  type_query("missing")
  await("results", "louiselm-recall index")
  save("search", page({ { snippet = "private" } }))
  type_query("bad")
  await("results", "Invalid Recall response")
  assert(not text("results"):find("private"))
end

T["keywords and preview arrive while hybrid is held, then hybrid replaces them"] = function()
  local save, root = fixture(false)
  local refined = page({ hit(4) })
  refined.mode = "hybrid"
  refined.rows[1].snippet = "refined"
  save("hybrid", refined)
  nvim.cmd("LouiselmRecall")
  type_query("held")
  await("status", "Keywords only")
  await("preview", "find violet")
  assert(nvim.wait(3000, function()
    return nvim.fn.filereadable(root .. "/pending") == 1
  end))
  assert(text("results"):find("find violet"))
  save("release", {})
  await("status", "hybrid")
  await("results", "refined")
  await("preview", "violet found")
  type_query("failed")
  await("status", "Hybrid unavailable")
  await("results", "find violet")
  await("preview", "find violet")
end

T["selecting, editing or closing stops pending hybrid work"] = function()
  local _, root = fixture(false)
  nvim.cmd("LouiselmRecall")
  for i, action in ipairs({ "move", "edit", "close" }) do
    type_query("held")
    await("preview", "find violet")
    local function count(name)
      local path = root .. "/" .. name
      return nvim.fn.filereadable(path) == 1 and #nvim.fn.readfile(path) or 0
    end
    assert(nvim.wait(3000, function()
      return count("pending") == i
    end))
    if action == "move" then
      key("<C-n>")
      await("preview", "violet found")
    elseif action == "edit" then
      type_query("other")
      await("status", "Model unavailable")
    else
      key("<Esc>")
    end
    assert(nvim.wait(3000, function()
      return count("stopped") == i
    end))
  end
  assert(not pane("results"))
end

T["missing binary is actionable and re-registration cancels pending work"] = function()
  local _, root = fixture(false)
  nvim.env.PATH = root .. "/empty"
  nvim.cmd("LouiselmRecall")
  type_query("missing")
  await("results", "Install")
  nvim.env.PATH = root .. ":/usr/bin"
  type_query("late")
  nvim.wait(20)
  Command.register()
  nvim.wait(200)
  assert(not pane("search") and nvim.fn.filereadable(root .. "/calls") == 0)
end

T["edits invalidate the previous choice immediately and Esc cancels an active search"] = function()
  local _, root = fixture(false)
  nvim.cmd("LouiselmRecall")
  type_query("violet")
  await("preview", "find violet")
  type_query("other")
  key("<CR>")
  assert(pane("search") and not pane("transcript"))
  await("preview", "find violet")
  -- Hold the response at a real process boundary until the picker closes.
  local path = root .. "/louiselm-recall"
  assert(nvim.fn.writefile({ "#!/bin/sh", 'echo ready > "' .. root .. '/ready"', "exec sleep 2" }, path) == 0)
  type_query("pending")
  assert(nvim.wait(3000, function()
    return nvim.fn.filereadable(root .. "/ready") == 1
  end))
  key("<Esc>")
  nvim.wait(100)
  assert(not pane("search") and not pane("results") and not pane("preview") and not pane("status"))
end

return T
