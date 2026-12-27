local MiniTest = require("mini.test")
local Chat = require("louiselm.ui.chat")
local Provenance = require("louiselm.output_provenance")

local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

local function fake_session(id, agent)
  local listeners = {}
  local session = {
    transcript = require("louiselm.session.transcript").new(),
    state = {
      id = id,
      agent = agent,
      acp_session_id = id .. "-acp",
      status = "ready",
      current_turn = 0,
      config_options = {},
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

  function session:enqueue(prompt, callback, _, display_text, contexts)
    local entry =
      { id = tostring(#self.prompts + 1), prompt = prompt, display_text = display_text, contexts = contexts }
    nvim.schedule(function()
      callback(entry.id)
      self:prompt(prompt, nil, nil, display_text, entry)
    end)
    return true
  end

  function session:prompt(prompt, _, _, display_text, entry)
    self.prompts[#self.prompts + 1] = prompt
    self:emit({
      type = "admission_settled",
      session_id = self.state.id,
      data = { turn_id = #self.prompts, result = "dispatched" },
    })
    self:emit({
      type = "prompt_dispatched",
      session_id = self.state.id,
      data = {
        turn_id = #self.prompts,
        prompt = type(prompt) == "string" and { { type = "text", text = prompt } } or prompt,
        display_text = display_text,
        queue_entry = entry,
      },
    })
    return #self.prompts
  end

  function session:cancel()
    self.state.status = "cancelling"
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

local function submit(chat, text)
  local session = chat.views[chat.current_id].session
  local before = #session.prompts
  assert(chat:submit(text))
  assert(nvim.wait(1000, function()
    return #session.prompts > before
  end, 10))
end

local function fake_api()
  return {
    registry = {},
    create_session = function()
      return nil, "not implemented in this test"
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
    refresh_agent_limits = function(_, agent, callback)
      callback({ agent = agent, status = "not_observed" })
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

local function read_file(path)
  return table.concat(nvim.fn.readfile(path), "\n")
end

local function read_bytes(path)
  local file = assert(nvim.uv.fs_open(path, "r", 0))
  local stat = assert(nvim.uv.fs_fstat(file))
  local content = assert(nvim.uv.fs_read(file, stat.size, 0))
  assert(nvim.uv.fs_close(file))
  return content
end

local function export(chat, session_id, path, fetch)
  local done, written_path, write_error = false, nil, nil
  local cancel, error_message = chat:to_markdown(session_id, path, function(value, err)
    written_path, write_error, done = value, err, true
  end, fetch)
  if cancel == nil then
    return nil, error_message
  end
  assert(nvim.wait(1000, function()
    return done
  end))
  return written_path, write_error
end

T["to_markdown"] = MiniTest.new_set({
  hooks = {
    post_case = function()
      for _, buffer in ipairs(nvim.api.nvim_list_bufs()) do
        if nvim.api.nvim_buf_is_valid(buffer) and nvim.api.nvim_buf_get_name(buffer):match("^louiselm://") then
          nvim.api.nvim_buf_delete(buffer, { force = true })
        end
      end
    end,
  },
})

T["to_markdown"]["exports the current session's full transcript, in order, with untruncated tool output"] = function()
  local session = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(session))

  submit(chat, "run the tests")
  session:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = {
      toolCallId = "tool-1",
      title = "Run tests",
      status = "in_progress",
      rawInput = { command = { "make", "test" } },
    },
  })
  local long_output = string.rep("ok\n", 200)
  session:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = { toolCallId = "tool-1", status = "completed", rawOutput = { stdout = long_output } },
  })
  session:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "All green." } },
  })

  local path = nvim.fn.tempname() .. ".md"
  local written_path, write_error = export(chat, nil, path)

  MiniTest.expect.equality(write_error, nil)
  MiniTest.expect.equality(written_path, path)
  local content = read_file(path)
  MiniTest.expect.equality(content:find("## User", 1, true) ~= nil, true)
  MiniTest.expect.equality(content:find("run the tests", 1, true) ~= nil, true)
  MiniTest.expect.equality(content:find("<sub>**Run tests** — completed</sub>", 1, true) ~= nil, true)
  MiniTest.expect.equality(content:find('"make"', 1, true) ~= nil, true)
  local ok_count = 0
  for _ in content:gmatch("ok") do
    ok_count = ok_count + 1
  end
  MiniTest.expect.equality(ok_count, 200)
  MiniTest.expect.equality(content:find("## Assistant", 1, true) ~= nil, true)
  MiniTest.expect.equality(content:find("All green.", 1, true) ~= nil, true)
  local user_pos = assert(content:find("## User", 1, true))
  local tool_pos = assert(content:find("## Tool", 1, true))
  local assistant_pos = assert(content:find("## Assistant", 1, true))
  MiniTest.expect.equality(user_pos < tool_pos, true)
  MiniTest.expect.equality(tool_pos < assistant_pos, true)

  nvim.fn.delete(path)
  chat:dispose()
end

T["to_markdown"]["exports a specific attached session by id, independent of the current session"] = function()
  local first = fake_session("session-1", "claude")
  local second = fake_session("session-2", "codex")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  submit(chat, "first message")
  assert(chat:attach(second))
  submit(chat, "second message")

  local path = nvim.fn.tempname() .. ".md"
  local written_path, write_error = export(chat, "session-1", path)

  MiniTest.expect.equality(write_error, nil)
  MiniTest.expect.equality(written_path, path)
  local content = read_file(path)
  MiniTest.expect.equality(content:find("first message", 1, true) ~= nil, true)
  MiniTest.expect.equality(content:find("second message", 1, true) ~= nil, false)
  MiniTest.expect.equality(content:find("session: session-1", 1, true) ~= nil, true)

  nvim.fn.delete(path)
  chat:dispose()
end

T["to_markdown"]["captures replayed user_chunk events from a resumed session alongside the agent's replies"] = function()
  local session = fake_session("session-1", "codex")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(session))

  session:emit({
    type = "user_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "what did we decide last time" } },
  })
  session:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "we decided to ship it" } },
  })

  local path = nvim.fn.tempname() .. ".md"
  assert(export(chat, nil, path))

  local content = read_file(path)
  local user_pos = assert(content:find("what did we decide last time", 1, true))
  local assistant_pos = assert(content:find("we decided to ship it", 1, true))
  MiniTest.expect.equality(user_pos < assistant_pos, true)

  nvim.fn.delete(path)
  chat:dispose()
end

T["to_markdown"]["only explicit Replace overwrites an existing file"] = function()
  -- Without an attached UI, confirm() always returns its default.
  local child = MiniTest.new_child_neovim()
  MiniTest.finally(child.stop)
  child.start({ "--noplugin", "-u", "NONE", "-i", "NONE" })
  child.api.nvim_ui_attach(120, 24, { rgb = true })
  child.lua([[
    vim.opt.rtp:prepend(vim.fn.getcwd())
    local api = assert(require("louiselm.session").new({
      mock = {
        provider = "test-service",
        command = vim.v.progpath,
        args = { "--headless", "--noplugin", "-u", "tests/mock/init.lua", "-c",
          "lua require('louiselm.dev.mock_agent').run()" },
      },
    }))
    local chat = assert(require("louiselm.ui.chat").new(api))
    assert(chat:new_session("mock"))
    local path = vim.fn.tempname() .. ".md"
    assert(vim.fn.writefile({ "keep this" }, path, "b") == 0)
    local original = assert(vim.uv.fs_stat(path))
    local function write(destination)
      local done, written, err
      assert(chat:to_markdown(nil, destination, function(value, reason)
        done, written, err = true, value, reason
      end))
      assert(vim.wait(3000, function() return done end))
      assert(err == nil, err)
      return written
    end
    for _, key in ipairs({ "\r", "k", vim.keycode("<Esc>") }) do
      vim.api.nvim_feedkeys(key, "nt", false)
      assert(write(path) == nil)
      assert(vim.deep_equal(vim.fn.readfile(path, "b"), { "keep this" }))
      assert(vim.uv.fs_stat(path).ino == original.ino)
    end
    local fresh = assert(write(path .. ".new"))
    vim.api.nvim_feedkeys("r", "nt", false)
    assert(write(path) == path and vim.fn.getfperm(path) == "rw-------")
    assert(vim.deep_equal(vim.fn.readfile(path, "b"), vim.fn.readfile(fresh, "b")))
    vim.fn.delete(fresh)
    vim.fn.delete(path)
    chat:dispose()
    api:dispose()
  ]])
end

T["to_markdown"]["exports the dispatched context once without pending attachments"] = function()
  local session = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  local path = nvim.fn.tempname() .. ".md"
  MiniTest.finally(function()
    chat:dispose()
    nvim.fn.delete(path)
  end)
  assert(chat:attach(session))
  assert(chat:queue_context({ label = "buffer", uri = "file:///buffer.lua" }))
  assert(chat:queue_context({ label = "file", uri = "file:///other.lua" }))
  assert(chat:queue_context({ label = "selection", text = "selected lines" }))
  assert(chat:queue_context({ label = "diagnostics", text = "missing symbol" }))
  submit(chat, "please explain")
  assert(chat:queue_context({ label = "pending", text = "not submitted" }))
  local content = read_bytes(assert(export(chat, nil, path)))
  local previous = 0
  for _, value in ipairs({
    "file:///buffer.lua",
    "file:///other.lua",
    "selected lines",
    "missing symbol",
    "please explain",
  }) do
    local start = assert(content:find(value, 1, true), value)
    assert(start > previous)
    MiniTest.expect.equality(content:find(value, start + 1, true), nil)
    previous = start
  end
  MiniTest.expect.equality(content:find("not submitted", 1, true), nil)
end

T["to_markdown"]["defaults to a generated path in the current working directory when no path is given"] = function()
  local cwd, directory = nvim.fn.getcwd(), nvim.fn.tempname()
  assert(nvim.fn.mkdir(directory) == 1)
  MiniTest.finally(function()
    nvim.fn.chdir(cwd)
    nvim.fn.delete(directory, "rf")
  end)
  nvim.fn.chdir(directory)
  local session = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  submit(chat, "hello")

  local first = assert(export(chat))
  local original = read_bytes(first)
  submit(chat, "another turn")
  local second = assert(export(chat))
  for _, path in ipairs({ first, second }) do
    MiniTest.expect.equality(nvim.fs.dirname(path), nvim.fn.getcwd())
    MiniTest.expect.equality(path:sub(-3), ".md")
    MiniTest.expect.equality(nvim.fn.filereadable(path), 1)
    MiniTest.expect.equality(nvim.fn.getfperm(path), "rw-------")
  end
  MiniTest.expect.equality(first ~= second, true)
  MiniTest.expect.equality(read_bytes(first), original)
  MiniTest.expect.equality(read_bytes(second):find("another turn", 1, true) ~= nil, true)
end

T["to_markdown"]["reports an error when no chat session is open"] = function()
  local chat = assert(Chat.new(fake_api()))

  local written_path, write_error = export(chat)

  MiniTest.expect.equality(written_path, nil)
  MiniTest.expect.equality(write_error, "no chat session is open")
end

T["to_markdown"]["reports an error when the given session id is not attached"] = function()
  local session = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(session))

  local written_path, write_error = export(chat, "does-not-exist", nvim.fn.tempname() .. ".md")

  MiniTest.expect.equality(written_path, nil)
  MiniTest.expect.equality(write_error, "session is not attached")
  chat:dispose()
end

T["to_markdown"]["reports a clean error instead of crashing when the destination directory does not exist"] = function()
  local session = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(session))
  submit(chat, "hello")

  local path = nvim.fn.tempname() .. "/nope/qa-export.md"
  local written_path, write_error = export(chat, nil, path)

  MiniTest.expect.equality(written_path, nil)
  MiniTest.expect.equality(write_error, "could not write markdown file: " .. path)
  chat:dispose()
end

T["to_markdown"]["reports an error once the chat UI is disposed"] = function()
  local session = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(session))
  chat:dispose()

  local written_path, write_error = export(chat)

  MiniTest.expect.equality(written_path, nil)
  MiniTest.expect.equality(write_error, "chat UI is disposed")
end

T["to_markdown"]["adds portable provenance metadata without changing transcript content"] = function()
  local session = fake_session("session-1", "codex")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(session))
  submit(chat, "secret original prompt")
  local path = nvim.fn.tempname() .. ".md"
  local result, failure
  local cancel = assert(chat:to_markdown(nil, path, function(value, err)
    result, failure = value, err
  end))
  assert(nvim.wait(1000, function()
    return result ~= nil or failure ~= nil
  end))
  MiniTest.expect.equality(type(cancel), "function")
  MiniTest.expect.equality(failure, nil)
  MiniTest.expect.equality(result, path)
  local marked = read_bytes(path)
  MiniTest.expect.equality(Provenance.inspect_markdown(marked).code, "not_managed")
  MiniTest.expect.equality(marked:find("secret original prompt", 1, true) ~= nil, true)
  MiniTest.expect.equality(nvim.uv.fs_stat(path).mode % 512, 384)
  nvim.fn.delete(path)
  chat:dispose()
end

T["to_markdown"]["cancellation before the scheduled write leaves no transcript file"] = function()
  local session = fake_session("session-1", "codex")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(session))
  local path = nvim.fn.tempname() .. ".md"
  local called = 0
  local cancel = assert(chat:to_markdown(nil, path, function(value, err)
    called = called + 1
    MiniTest.expect.equality(value, nil)
    MiniTest.expect.equality(err, "transcript export cancelled")
  end))
  cancel()
  assert(nvim.wait(1000, function()
    return called == 1
  end))
  MiniTest.expect.equality(nvim.uv.fs_stat(path), nil)
  chat:dispose()
end

return T
