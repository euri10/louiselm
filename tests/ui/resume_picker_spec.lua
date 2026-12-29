local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim runs this integration fixture.
local nvim = vim
local T = MiniTest.new_set({ parametrize = { { "" }, { "!" } } })

-- A screenshot RPC can wake a stalled redraw. Read the attached terminal
-- in a separate Neovim without querying the editor after the choice.
local function terminal(child)
  local viewer = MiniTest.new_child_neovim()
  MiniTest.finally(function()
    viewer.stop()
  end)
  viewer.start({ "--noplugin", "-u", "NONE", "-i", "NONE" })
  viewer.o.columns, viewer.o.lines = 108, 34
  local channel = viewer.fn.jobstart(
    { nvim.v.progpath, "--server", child.v.servername, "--remote-ui" },
    { term = true }
  )
  assert(channel > 0)
  local function expect(text)
    viewer.lua(
      [[
      local text = ...
      local screen
      local found = vim.wait(4000, function()
        screen = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"):gsub(" +\n", "\n")
        return screen:find(text, 1, true) ~= nil
      end, 10)
      assert(found, "missing terminal text " .. text .. " in " .. screen)
    ]],
      { text }
    )
  end
  expect("[No Name]")
  return function(keys)
    viewer.fn.chansend(channel, keys)
  end, expect
end

local function editor(snacks, with_terminal)
  local child, root = MiniTest.new_child_neovim(), nvim.fn.tempname()
  MiniTest.finally(function()
    child.stop()
    nvim.fn.delete(root, "rf")
  end)
  child.start({ "--noplugin", "-u", "NONE", "-i", "NONE" })
  local send, expect
  if with_terminal then
    send, expect = terminal(child)
  else
    child.api.nvim_ui_attach(108, 32, { rgb = true })
  end
  local mini = nvim.env.MINI_NVIM_PATH or (nvim.fn.getcwd() .. "/.deps/mini.nvim")
  local provider = nvim.env.SNACKS_NVIM_PATH or (nvim.fn.fnamemodify(mini, ":h") .. "/snacks.nvim")
  child.lua(
    [[
    local dir, provider = ...
    for _, name in ipairs({ "STATE", "CONFIG", "DATA", "CACHE" }) do
      vim.env["XDG_" .. name .. "_HOME"] = dir .. "/" .. name
    end
    vim.opt.rtp:prepend(vim.fn.getcwd())
    if provider then
      vim.opt.rtp:prepend(provider)
      require("snacks").setup({ picker = { enabled = true, ui_select = true, auto_confirm = false } })
    end
    local agent = {
      provider = "test", command = vim.v.progpath,
      args = { "--headless", "--noplugin", "-i", "NONE", "-u", vim.fn.getcwd() .. "/tests/mock/init.lua",
        "-c", "lua require('louiselm.dev.mock_agent').run({listed_sessions={'a-new','b-middle','c-zephyr'}," ..
          "replay_updates={{sessionUpdate='user_message_chunk',content={type='text',text='earlier question'}}," ..
          "{sessionUpdate='agent_message_chunk',content={type='text',text='old reply'}}}})" },
    }
    assert(require("louiselm").setup({ agents = { mock = agent } }))
  ]],
    { root, snacks and provider or false }
  )
  return child, send, expect
end

for _, picker in ipairs({ "native", "Snacks" }) do
  for _, start in ipairs({ "fresh", "existing Chat" }) do
    T[picker .. " Resume shows history and prompt without another key, " .. start] = function(bang)
      local child, send, expect = editor(picker == "Snacks", true)
      if start == "existing Chat" then
        send(":LouiselmChat\r")
        expect("Your turn")
        send("\027")
      end
      send(":LouiselmResume" .. bang .. "\r")
      expect(picker == "native" and "Type number" or "a-new")
      send(picker == "native" and "1\r" or "\r")
      expect("old reply")
      expect("earlier question")
      expect("status=ready")
      expect("\n>\n")
      expect("-- INSERT --")
      MiniTest.expect.equality(child.api.nvim_get_current_line(), "> ")
      MiniTest.expect.equality(child.api.nvim_get_mode().mode, "i")
      child.lua('require("louiselm.ui.chat.command").register()')
    end
  end
end

local function expect_oldest(child)
  child.lua([[
    local sessions = require("louiselm.session")
    assert(vim.wait(4000, function() return sessions.identity("c-zephyr") == "mock/c-zephyr" end))
    assert(#sessions.exit_verdict() == 1)
    require("louiselm.ui.chat.command").register()
  ]])
end

T["native Resume offers full history next to the newest result and loads the last page"] = function(bang)
  local child = editor(false)
  child.lua(
    [[
    vim.api.nvim_feedkeys("2\r3\r", "nt", false)
    vim.cmd("LouiselmResume" .. ...)
    assert(vim.wait(4000, function() return #require("louiselm.session").exit_verdict() > 0 end))
  ]],
    { bang }
  )
  expect_oldest(child)
end

T["Snacks can expand a search with no recent matches and keeps the query"] = function(bang)
  local child = editor(true)
  child.cmd("LouiselmResume" .. bang)
  child.lua([[
    assert(vim.wait(4000, function()
      local p = Snacks.picker.get()[1]
      return p and p.shown and p:is_focused() and not p:is_active()
    end))
    local picker = Snacks.picker.get()[1]
    assert(picker:count() == 2 and picker.list:get(2).text:find("Search full history", 1, true))
    assert(picker.opts.title:find("Ctrl-L", 1, true))
    picker.input:set("zephyr")
    picker:find()
    assert(vim.wait(2000, function() return not picker:is_active() and picker.list:count() == 0 end))
  ]])
  child.type_keys("<C-l>")
  child.lua([[
    assert(vim.wait(4000, function()
      local picker = Snacks.picker.get()[1]
      return picker and picker.shown and not picker:is_active() and picker:count() == 3
    end))
    local picker = Snacks.picker.get()[1]
    assert(picker.input:get() == "zephyr" and picker.list:count() == 1)
    picker:action("confirm")
  ]])
  expect_oldest(child)
end

T["a busy Snacks selector cannot strand a paused discovery"] = function(bang)
  local child = editor(true)
  child.lua(
    [[
    local cancelled = false
    local api = {}
    function api:on_agent_limits()
      return function() end
    end
    function api:discover_sessions(options)
      options.on_recent({{agent="other", session_id="recent", cwd="/tmp"}}, {}, function()
        error("unexpected expansion")
      end)
      return true, nil, function() cancelled = true return true end
    end
    local chat = assert(require("louiselm.ui.chat").new(api))
    vim.ui.select({"one","two"}, {prompt="Pending"}, function() end)
    local pending = assert(Snacks.picker.get()[1])
    assert(chat:resume_session(... == "!"))
    assert(vim.wait(1000, function() return cancelled end))
    assert(not pending.closed)
    pending:close()
    chat:dispose()
  ]],
    { bang }
  )
end

return T
