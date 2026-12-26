local MiniTest = require("mini.test")
local T = MiniTest.new_set()
local equal = MiniTest.expect.equality
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim

local function editor(mode, picker)
  local child = MiniTest.new_child_neovim()
  MiniTest.finally(function()
    if child.is_running() then
      child.lua('require("louiselm.ui.chat.command").register()')
      child.stop()
    end
  end)
  child.start({ "--noplugin", "-u", "NONE", "-i", "NONE" })
  child.api.nvim_ui_attach(110, 24, { rgb = true })
  child.lua(
    [[
    vim.opt.rtp:prepend(vim.fn.getcwd())
    local mode, picker = ...
    local agent = {
      provider = "test-service", command = "python3",
      args = {vim.fn.getcwd() .. "/tests/mock/temporary.py", vim.fn.tempname(), mode},
    }
    assert(require("louiselm").setup({agents = { example = agent, second = picker and agent or nil }}))
  ]],
    { mode, picker }
  )
  return child
end

local function lines(child)
  return table.concat(child.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
end

T["temporary start marks the first prompt and confirms both single and grouped Close"] = function()
  local child = editor("supported")
  equal(child.fn.getcompletion("LouiselmSessionNew ", "cmdline"), { "temporary" })
  child.cmd("LouiselmSessionNew temporary")
  child.lua([[
    assert(vim.wait(6000, function() return require("louiselm.session").identity("one-off") ~= nil end))
  ]])
  assert(lines(child):find("Temporary · No Codex transcript or Resume · Other records and files may remain", 1, true))
  assert(child.wo.winbar:find("Temporary", 1, true))
  child.type_keys("<Esc>GAdraft<Esc>")
  for _, suffix in ipairs({ "", " session-1" }) do
    local output = child.lua(
      [[
      vim.api.nvim_feedkeys("k", "nt", false)
      return vim.api.nvim_exec2("LouiselmSessionClose" .. ..., {output=true}).output
    ]],
      { suffix }
    )
    assert(output:find("Conversation and Staged context will be lost", 1, true), output)
    assert(lines(child):find("draft", 1, true))
  end
  child.lua([[
    vim.api.nvim_feedkeys("c", "nt", false)
    vim.cmd.LouiselmSessionClose()
    assert(vim.wait(6000, function() return #require("louiselm.session").exit_verdict() == 0 end))
  ]])
  child.cmd("LouiselmSessionNew")
  child.lua([[assert(vim.wait(6000, function() return require("louiselm.session").identity("saved") ~= nil end))]])
  equal(lines(child):find("Temporary", 1, true), nil)
end

T["a stopped temporary chat retains the draft and never offers Resume"] = function()
  local child = editor("supported")
  child.cmd("LouiselmSessionNew temporary")
  child.type_keys("<Esc>GAdraft<Esc>")
  child.lua([[
    local sessions = require("louiselm.session")
    assert(vim.wait(6000, function() return sessions.identity("one-off") ~= nil end))
    local _,_,session = sessions.identity("one-off")
    assert(session:dispose("Stopped"))
    assert(vim.wait(6000, function() return session:inspect().status == "disposed" end))
  ]])
  equal(child.wo.winbar:find("Resume this Session", 1, true), nil)
  equal(lines(child):find("Use :LouiselmResume", 1, true), nil)
  MiniTest.expect.error(function()
    child.cmd("LouiselmResume")
  end, "cannot be resumed")
  assert(lines(child):find("draft", 1, true))
end

T["old Agent refuses temporary chat before dispatch"] = function()
  local child = editor("old")
  child.cmd("LouiselmSessionNew temporary")
  assert(nvim.wait(6000, function()
    return lines(child):find("does not advertise temporary Sessions", 1, true) ~= nil
  end))
  equal(child.lua_get('#require("louiselm.session").exit_verdict()'), 0)
end

T["misspelled temporary mode never starts an ordinary Session"] = function()
  local child = editor("supported")
  MiniTest.expect.error(function()
    child.cmd("LouiselmSessionNew temp")
  end, "use :LouiselmSessionNew")
  equal(child.lua_get('#require("louiselm.session").exit_verdict()'), 0)
end

T["the Agent picker carries the one-time choice and cancellation creates nothing"] = function()
  local child = editor("supported", true)
  child.lua([[
    local sessions = require("louiselm.session")
    vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nt", false)
    vim.cmd("LouiselmSessionNew temporary")
    assert(#sessions.exit_verdict() == 0)
    vim.api.nvim_feedkeys(vim.keycode("2<CR>"), "nt", false)
    vim.cmd("LouiselmSessionNew temporary")
    assert(vim.wait(6000, function() return sessions.identity("one-off") == "second/one-off" end))
  ]])
  assert(lines(child):find("No Codex transcript or Resume", 1, true))
end

return T
