local MiniTest = require("mini.test")
local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- Neovim runs this integration fixture.
local nvim = vim

-- Keep real mappings, input providers and the local ACP peer in a disposable editor.
local function start(mode, gate)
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
    local mode, gate = ...
    local run = "lua require('louiselm.dev.mock_agent').run()"
    if mode == "hold" then
      run = [=[
        lua require("louiselm.dev.mock_agent").run({ prompt_updates = {
          { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "partial" } },
        } })
      ]=]
    elseif gate then
      -- Synthetic ordering. Each file releases one chunk after the editor has made its edit.
      run = [=[
        lua local i = 0
        require("louiselm.dev.mock_agent").run({ chunks = function()
          i = i + 1
          assert(vim.wait(10000, function() return vim.fn.filereadable(vim.env.INLINE_GATE .. i) == 1 end, 5))
          if i == 1 then return "PART" end
        end })
      ]=]
    end
    vim.opt.rtp:prepend(vim.fn.getcwd())
    vim.g.mapleader = " "
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "first", "middle", "third" })
    assert(require("louiselm").setup({ agents = { mock = {
      provider = "test-service",
      command = vim.v.progpath,
      args = { "--headless", "--noplugin", "-i", "NONE", "-u", vim.fn.getcwd() .. "/tests/mock/init.lua",
        "-c", run },
      env = { LOUISELM_MOCK_MODE = mode, LOUISELM_MOCK_RESPONSE = "NEW", INLINE_GATE = gate },
    } } }))
  ]],
    { mode, gate }
  )
  return child
end

local function expect_released(child)
  local namespace = child.api.nvim_get_namespaces()["louiselm.inline"]
  MiniTest.expect.equality(child.api.nvim_buf_get_extmarks(0, namespace, 0, -1, {}), {})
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

T["stopping Inline after a chunk leaves the selection untouched"] = function()
  local child = start("hold")
  child.api.nvim_buf_set_lines(0, 0, -1, false, { "original", "next" })
  local tick = child.api.nvim_buf_get_changedtick(0)
  child.lua([[
    vim.api.nvim_feedkeys(vim.keycode("ggV:LouiselmInline<CR>replace<CR><Esc>"), "xt", false)
    local session = assert(require("louiselm.session").exit_verdict()[1]).session
    local received = false
    session:on(function(event)
      if event.type == "chunk" then vim.schedule(function() received = true end) end
    end)
    assert(vim.wait(6000, function() return received end, 5), "missing first chunk")
    vim.cmd("LouiselmCancel")
  ]])
  wait_for_turn(child)
  MiniTest.expect.equality(child.api.nvim_buf_get_lines(0, 0, -1, false), { "original", "next" })
  MiniTest.expect.equality(child.api.nvim_buf_get_changedtick(0), tick)
  expect_released(child)
end

T["streaming Inline"] = MiniTest.new_set({
  parametrize = {
    {
      "ggOintro<Esc>",
      "ggdd",
      { "intro", "one", "old", "keep" },
      { "one", "PARTNEW", "keep" },
      { "one", "old", "keep" },
    },
    { "ggdd", "ggOintro<Esc>", { "old", "keep" }, { "intro", "PARTNEW", "keep" }, { "intro", "old", "keep" } },
    { "ggj0lrX", "", { "one", "oXd", "keep" }, { "one", "oXd", "keep" } },
    { "", "ggj0lrX", { "one", "old", "keep" }, { "one", "oXd", "keep" } },
  },
})

T["streaming Inline"]["checks the target before a single undoable replacement"] = function(
  before,
  between,
  pending,
  expected,
  restored
)
  local gate = nvim.fn.tempname()
  MiniTest.finally(function()
    nvim.fn.delete(gate .. "1")
    nvim.fn.delete(gate .. "2")
  end)
  local child = start("static", gate)
  child.api.nvim_buf_set_lines(0, 0, -1, false, { "one", "old", "keep" })
  child.type_keys("ggjV:LouiselmInline<CR>replace<CR><Esc>" .. before)
  child.lua([[
    local session = assert(require("louiselm.session").exit_verdict()[1]).session
    session:on(function(event)
      if event.type == "chunk" then vim.schedule(function() vim.g.received = true end) end
    end)
  ]])
  assert(nvim.fn.writefile({}, gate .. "1") == 0)
  child.lua("assert(vim.wait(6000, function() return vim.g.received end, 5), 'missing first chunk')")
  local waiting = child.api.nvim_buf_get_lines(0, 0, -1, false)
  if between ~= "" then
    child.type_keys(between)
  end
  assert(nvim.fn.writefile({}, gate .. "2") == 0)
  wait_for_turn(child)
  MiniTest.expect.equality(child.api.nvim_buf_get_lines(0, 0, -1, false), expected)
  if restored then
    child.type_keys("u")
    MiniTest.expect.equality(child.api.nvim_buf_get_lines(0, 0, -1, false), restored)
  end
  MiniTest.expect.equality(waiting, pending)
  expect_released(child)
  local messages = child.lua_get('vim.fn.execute("messages")')
  local _, warnings = messages:gsub("inline target changed", "")
  MiniTest.expect.equality(warnings, restored and 0 or 1)
  child.lua('require("louiselm.ui.chat.command").register()')
  MiniTest.expect.equality(child.lua_get('#require("louiselm.session").exit_verdict()'), 0)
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
  expect_released(child)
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
