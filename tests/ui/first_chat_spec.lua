local MiniTest = require("mini.test")
local T = MiniTest.new_set()
local equal = MiniTest.expect.equality
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim

local function editor(kind, gate)
  local child = MiniTest.new_child_neovim()
  MiniTest.finally(function()
    if child.is_running() then
      child.lua('require("louiselm.ui.chat.command").register()')
      child.stop()
    end
  end)
  child.start({ "--noplugin", "-u", "NONE", "-i", "NONE" })
  child.api.nvim_ui_attach(100, 28, { rgb = true })
  child.lua(
    [=[
    local kind, gate = ...
    vim.g.gate = gate
    vim.env.XDG_STATE_HOME = vim.fn.tempname()
    vim.opt.rtp:prepend(vim.fn.getcwd())
    local mock = {
      provider = "test-service", command = vim.v.progpath,
      args = { "--headless", "--noplugin", "-i", "NONE", "-u", vim.fn.getcwd() .. "/tests/mock/init.lua", "-c",
        [[lua
          if vim.env.TEST_GATE then
            assert(vim.wait(10000, function() return vim.fn.filereadable(vim.env.TEST_GATE) == 1 end, 5))
          end
          require("louiselm.dev.mock_agent").run({config_options = vim.env.TEST_OPTIONS and {
            {id="model",name="Model",type="select",currentValue="small",options={{name="Small",value="small"}}},
            {id="effort",name="Effort",type="select",currentValue="low",options={{name="Low",value="low"}}},
          } or nil})
        ]] },
      env = { TEST_GATE = gate, TEST_OPTIONS = kind == "settings" and "yes" or nil },
    }
    local missing = {provider = "test-service", command = "louiselm-missing-first-chat"}
    local agents = { example = mock }
    if kind == "missing" or kind == "mixed" then
      agents = { absent = missing, available = kind == "mixed" and mock or nil }
    end
    if kind == "custom" then
      vim.g.mapleader = " "
      vim.keymap.set("n", "<leader>lsw", "<Nop>")
      vim.keymap.set("n", "<F6>", "<Cmd>LouiselmCancel<CR>")
    end
    assert(require("louiselm").setup({agents = agents, keymaps = kind ~= "custom"}))
  ]=],
    { kind, gate }
  )
  return child
end

-- Answer the built-in inputlist in the same RPC as startup, including when
-- the Session becomes ready before the command returns.
local function start(child, command, settings)
  return child.lua(
    [[
    local command, settings = ...
    if settings then vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nt", false) end
    return vim.api.nvim_exec2(command .. "\n" .. [=[
      lua assert(vim.wait(6000, function() return (vim.fn.getbufline(vim.g.chat or "%",2)[1] or ""):find("status=ready", 1, true) ~= nil end, 5))
    ]=], {output = true}).output
  ]],
    { command, settings }
  )
end

local function screen(child)
  local lines = {}
  for _, row in ipairs(child.get_screenshot().text) do
    lines[#lines + 1] = nvim.trim(table.concat(row))
  end
  return table.concat(lines, "\n")
end

local question = "Where does this project start?"
local function send(child, text)
  if child.fn.mode() == "n" then
    child.type_keys("<CR>")
  end
  equal(child.fn.mode(), "i")
  child.type_keys(text, "<CR>")
  child.lua(
    [[
    local question = ...
    assert(vim.wait(6000, function()
      local state = require("louiselm.session").exit_verdict()[1].session:inspect()
      return state.status == "ready" and state.current_turn == 1 and vim.fn.index(vim.fn.getline(1,"$"), question) >= 0
    end, 5), vim.inspect(vim.fn.getline(1,"$")))
  ]],
    { question }
  )
  equal(screen(child):find("Insert Enter", 1, true), nil)
end

T["first question"] = MiniTest.new_set({ parametrize = { { "plain" }, { "settings" } } })
T["first question"]["sends the README question, opens a second Session and switches back"] = function(kind)
  local child = editor(kind)
  local settings = kind == "settings"
  local menu = start(child, "LouiselmChat", settings)
  if settings then
    assert(menu:find("Esc keeps defaults", 1, true) and menu:find("Enter", 1, true), menu)
  end
  local keys = screen(child)
  assert(keys:find("Normal Enter", 1, true) and keys:find("Insert Enter", 1, true), keys)
  assert(keys:find("\\lC", 1, true) and keys:find("\\lsw", 1, true), keys)
  local first = child.api.nvim_get_current_buf()
  send(child, question)
  child.type_keys("<Esc>")
  start(child, "LouiselmSessionNew", settings)
  assert(child.api.nvim_get_current_buf() ~= first)
  equal(child.fn.getline("$"), "> ")
  child.type_keys("<Esc>", "\\lsw1<CR>")
  equal(child.api.nvim_get_current_buf(), first)
  equal(child.fn.getline("$"), "> ")
  equal(
    child.lua_get([[vim.tbl_map(function(v) return v.session:inspect().current_turn end,
    require("louiselm.session").exit_verdict())]]),
    { 1, 0 }
  )
end

T["disabled defaults show the remapped Stop and a command for Switch"] = function()
  local child = editor("custom")
  start(child, "LouiselmChat", false)
  local keys = screen(child)
  assert(keys:find("<F6>", 1, true) and keys:find(":LouiselmSessionSwitch", 1, true), keys)
  equal(keys:find("lsw", 1, true), nil)
  equal(child.fn.maparg(" lsw", "n"), "<Nop>")
end

T["rapid Enter twice on a ready draft dispatches only once"] = function()
  local child = editor("plain")
  start(child, "LouiselmChat", false)
  equal(child.fn.mode(), "i")
  child.api.nvim_input(question .. "\r\r")
  local turns = child.lua([[
    local session = require("louiselm.session").exit_verdict()[1].session
    assert(vim.wait(6000, function()
      local state, queue = session:inspect(), session:queue_inspect()
      return state.status == "ready" and state.current_turn > 0
        and not queue.pending and not queue.active and #queue.entries == 0
    end, 5))
    return session:inspect().current_turn
  ]])
  equal(turns, 1)
end

T["two early sends and Stop keep the draft until one explicit ready send"] = function()
  local gate = nvim.fn.tempname()
  local child = editor("settings", gate)
  child.cmd("LouiselmChat")
  local starting = screen(child)
  child.api.nvim_input(question .. "\r\r\027")
  child.lua([[vim.api.nvim_exec2("silent! LouiselmCancel", {output=true})]])
  local menu = start(child, "call writefile([], g:gate)", true)
  equal(menu:find("session options", 1, true), nil)
  equal(child.fn.getline("$"), "> " .. question)
  equal(child.lua_get([[require("louiselm.session").exit_verdict()[1].session:inspect().current_turn]]), 0)
  assert(starting:find("ready", 1, true), starting)
  assert(screen(child):find("Ready", 1, true))
  send(child, "")
end

T["a late menu leaves another buffer alone and can still be opened explicitly"] = function()
  local child = editor("settings", nvim.fn.tempname())
  child.cmd("LouiselmChat")
  child.type_keys("<Esc>")
  child.cmd("let g:chat = bufnr() | enew")
  local other = child.api.nvim_get_current_buf()
  local menu = start(child, "call writefile([], g:gate)", true)
  equal(menu:find("session options", 1, true), nil)
  equal(child.api.nvim_get_current_buf(), other)
  child.api.nvim_set_current_buf(child.g.chat)
  assert(start(child, "LouiselmSessionOptions", true):find("Model: Small", 1, true))
end

T["the Agent picker marks a missing command and Esc starts nothing"] = function()
  local child = editor("mixed")
  local menu = child.lua([[
    vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nt", false)
    return vim.api.nvim_exec2("LouiselmChat", {output=true}).output
  ]])
  equal(child.lua_get('#require("louiselm.session").exit_verdict()'), 0)
  assert(menu:find("absent (command not found)", 1, true) and menu:find("2: available\n", 1, true), menu)
end

T["one missing command names the program, PATH and health"] = function()
  local child = editor("missing")
  local output = child.lua([[return vim.api.nvim_exec2("silent! LouiselmChat", {output=true}).output]])
  for _, word in ipairs({ "louiselm-missing-first-chat", "PATH", ":checkhealth louiselm" }) do
    assert(output:find(word, 1, true), output)
  end
end

return T
