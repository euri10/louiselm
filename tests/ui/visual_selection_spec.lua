local MiniTest = require("mini.test")
local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- Neovim runs this integration fixture.
local nvim = vim

-- Keep real mappings, input providers and the local ACP peer in a disposable editor.
local function start(mode)
  local child = MiniTest.new_child_neovim()
  MiniTest.finally(function()
    if child.is_running() then
      child.lua('require("louiselm.ui.chat.command").register()')
      child.stop()
    end
  end)
  child.start({ "--noplugin", "-u", "NONE", "-i", "NONE" })
  child.lua(
    [[
    local mode = ...
    vim.opt.rtp:prepend(vim.fn.getcwd())
    vim.g.mapleader = " "
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "first", "middle", "third" })
    assert(require("louiselm").setup({ agents = { mock = {
      provider = "test-service",
      command = vim.v.progpath,
      args = { "--headless", "--noplugin", "-i", "NONE", "-u", vim.fn.getcwd() .. "/tests/mock/init.lua",
        "-c", "lua require('louiselm.dev.mock_agent').run()" },
      env = { LOUISELM_MOCK_MODE = mode, LOUISELM_MOCK_RESPONSE = "NEW" },
    } } }))
  ]],
    { mode }
  )
  return child
end

local function wait_for_turn(child)
  child.lua([[
    local session = assert(require("louiselm.session").exit_verdict()[1], "missing Session").session
    assert(vim.wait(6000, function()
      return session:inspect().status == "ready" and session:inspect().current_turn == 1
    end, 5), "mock turn did not complete")
    local drained = false
    vim.schedule(function() drained = true end)
    assert(vim.wait(1000, function() return drained end, 5))
  ]])
end

T["Inline"] = MiniTest.new_set({
  parametrize = {
    { "ggV<Esc>GV lereplace<CR>" },
    { "GV lereplace<CR>" },
    { "GV<Esc>gg lereplace<CR>" },
    { "GV:LouiselmInline<CR>replace<CR>" },
  },
})

T["Inline"]["replaces only the selected line"] = function(keys)
  local child = start("static")
  child.type_keys(keys)
  wait_for_turn(child)
  MiniTest.expect.equality(child.api.nvim_buf_get_lines(0, 0, -1, false), { "first", "middle", "NEW" })
end

T["unrelated Ex addresses cannot replace the last selection"] = function()
  local child = start("static")
  child.type_keys("ggV<Esc>")
  MiniTest.expect.error(function()
    child.type_keys(":3LouiselmInline<CR>")
  end, "range does not match the visual selection")
  MiniTest.expect.equality(child.lua_get('#require("louiselm.session").exit_verdict()'), 0)
end

T["cancelled Inline starts no Session"] = function()
  local child = start("static")
  child.type_keys("ggV<Esc>GV le<Esc>")
  MiniTest.expect.equality(child.lua_get('#require("louiselm.session").exit_verdict()'), 0)
  MiniTest.expect.equality(child.api.nvim_buf_get_lines(0, 0, -1, false), { "first", "middle", "third" })
end

T["delayed input keeps the original buffer and selection"] = function()
  local child = start("static")
  local mini = nvim.env.MINI_NVIM_PATH or (nvim.fn.getcwd() .. "/.deps/mini.nvim")
  local snacks = nvim.env.SNACKS_NVIM_PATH or (nvim.fn.fnamemodify(mini, ":h") .. "/snacks.nvim")
  child.lua('vim.opt.rtp:prepend(...); require("snacks").setup({ input = { enabled = true } })', { snacks })
  local window = child.api.nvim_get_current_win()
  local source = child.api.nvim_get_current_buf()
  child.type_keys("ggV<Esc>GV le")
  MiniTest.expect.equality(child.lua_get("vim.bo.filetype"), "snacks_input")
  local other = child.api.nvim_create_buf(true, false)
  child.api.nvim_buf_set_lines(other, 0, -1, false, { "other" })
  child.api.nvim_win_set_buf(window, other)
  child.api.nvim_set_current_line("replace")
  child.type_keys("<CR>")
  wait_for_turn(child)
  MiniTest.expect.equality(child.api.nvim_buf_get_lines(source, 0, -1, false), { "first", "middle", "NEW" })
  MiniTest.expect.equality(child.api.nvim_buf_get_lines(other, 0, -1, false), { "other" })
end

T["Chat"] = MiniTest.new_set({
  parametrize = {
    { "ggjV ls", "2-2", "middle" },
    { "ggV<Esc>GV ls", "3-3", "third" },
    { "G0lvll:LouiselmSendSelection<CR>", "3-3", "hir" },
    { "GV:LouiselmSendSelection<CR>", "3-3", "third" },
  },
})

T["Chat"]["sends the exact selection to the echo peer"] = function(keys, location, selected)
  local child = start("echo")
  local source = child.api.nvim_get_current_buf()
  child.cmd("LouiselmChat")
  local chat = child.api.nvim_get_current_buf()
  child.lua([[
    local session = require("louiselm.session").exit_verdict()[1].session
    assert(vim.wait(6000, function() return session:inspect().status == "ready" end, 5))
    session:on(function(event)
      if event.type == "chunk" then vim.g.echoed = event.data.text or event.data.content.text end
    end)
  ]])
  child.api.nvim_set_current_buf(source)
  child.type_keys(keys, "<Esc>")
  child.api.nvim_set_current_buf(chat)
  child.type_keys("Ahello<CR>")
  wait_for_turn(child)
  MiniTest.expect.equality(
    child.lua_get("vim.g.echoed"),
    "Selection from [No Name]:" .. location .. "\n```\n" .. selected .. "\n```"
  )
end

return T
