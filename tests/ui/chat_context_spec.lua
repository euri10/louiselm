local MiniTest = require("mini.test")
local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- Neovim runs this integration fixture.
local nvim = vim

local function tutor()
  local child = MiniTest.new_child_neovim()
  MiniTest.finally(function()
    if child.is_running() then
      child.lua('require("louiselm.ui.chat.command").register()')
      child.stop()
    end
  end)
  child.start({ "--noplugin", "-u", "NONE", "-i", "NONE" })
  child.lua([[
    vim.opt.rtp:prepend(vim.fn.getcwd())
    assert(require("louiselm").setup({ agents = { mock = {
      provider = "test-service",
      command = vim.v.progpath,
      args = { "--headless", "--noplugin", "-i", "NONE", "-u", vim.fn.getcwd() .. "/tests/mock/init.lua",
        "-c", "lua require('louiselm.dev.mock_agent').run()" },
    } } }))
    vim.cmd.LouiselmTutor()
    vim.cmd.normal({ "ggV", bang = true })
    vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx!", false)
    vim.cmd.LouiselmChat()
    local session = require("louiselm.session").exit_verdict()[1].session
    assert(vim.wait(6000, function() return session:inspect().status == "ready" end, 5))
    session:on(function(event)
      if event.type == "prompt_dispatched" then vim.g.sent = event.data.prompt end
      if event.type == "chunk" then vim.g.echoed = event.data.text or event.data.content.text end
    end)
  ]])
  return child, child.api.nvim_get_current_buf()
end

local function submit(child, chat)
  MiniTest.expect.equality(child.lua_get("vim.g.sent == nil"), true)
  child.api.nvim_set_current_buf(chat)
  child.type_keys("<Esc>GAhello<CR>")
  child.lua("assert(vim.wait(6000, function() return vim.g.echoed ~= nil end, 5))")
  local sent = child.lua_get("vim.g.sent")
  MiniTest.expect.equality(#sent, 2)
  MiniTest.expect.equality(sent[2].text == "hello", true)
  MiniTest.expect.equality(sent[1].text == child.lua_get("vim.g.echoed"), true)
  return sent[1].text
end

T["tutorial"] = MiniTest.new_set({
  parametrize = {
    { "LouiselmMentionBuffer", "buffer" },
    { "LouiselmSendSelection", "selection" },
    { "LouiselmDiagnostics", "diagnostics" },
  },
})

T["tutorial"]["stages only the invoking file until submission"] = function(command, kind)
  local child, chat = tutor()
  child.cmd("vnew beta.txt")
  child.api.nvim_buf_set_lines(0, 0, -1, false, { "ignore", "chosen" })
  local path = child.api.nvim_buf_get_name(0)
  child.type_keys("<Esc>GV<Esc>")
  child.lua([[
    vim.diagnostic.set(vim.api.nvim_create_namespace("test"), 0, {
      { lnum = 1, col = 0, severity = vim.diagnostic.severity.ERROR, message = "beta problem" },
    })
  ]])
  child.cmd(command)
  local chip = child.api.nvim_buf_get_lines(chat, -2, -1, false)[1]
  local echoed = submit(child, chat)
  local location = path .. (kind == "selection" and ":2-2" or "")
  MiniTest.expect.equality(chip == "> [context: " .. kind .. ": " .. location .. "] ", true)
  if kind == "buffer" then
    MiniTest.expect.equality(echoed == "Current buffer: " .. path, true)
  elseif kind == "selection" then
    MiniTest.expect.equality(echoed == "Selection from " .. location .. "\n```\nchosen\n```", true)
  else
    MiniTest.expect.equality(nvim.startswith(echoed, "Diagnostics for " .. path .. " ("), true)
    MiniTest.expect.equality(nvim.endswith(echoed, "\nERROR 2:1: beta problem\n```"), true)
  end
end

T["refuses a wiped Chat source"] = function()
  local child, chat = tutor()
  child.cmd("bwipeout! docs/tutorial.md")
  for _, command in ipairs({ "LouiselmMentionBuffer", "LouiselmDiagnostics", "LouiselmSendSelection" }) do
    MiniTest.expect.error(function()
      child.cmd(command)
    end, "context source buffer is no longer loaded")
  end
  MiniTest.expect.equality(child.api.nvim_buf_get_lines(chat, -2, -1, false)[1] == "> ", true)
end

T["a Session opened from Chat inherits the file fallback"] = function()
  local child = tutor()
  child.cmd("LouiselmSessionNew")
  child.cmd("LouiselmMentionBuffer")
  MiniTest.expect.equality(nvim.endswith(child.api.nvim_get_current_line(), "/docs/tutorial.md] "), true)
end

T["file picker"] = MiniTest.new_set({ parametrize = { { "switch" }, { "wipe" }, { "stop" }, { "dispose" } } })

T["file picker"]["binds the Session before the provider delivers the choice"] = function(action)
  local child, first = tutor()
  local mini = nvim.env.MINI_NVIM_PATH or (nvim.fn.getcwd() .. "/.deps/mini.nvim")
  local snacks = nvim.env.SNACKS_NVIM_PATH or (nvim.fn.fnamemodify(mini, ":h") .. "/snacks.nvim")
  child.cmd("LouiselmSessionNew")
  local second = child.api.nvim_get_current_buf()
  child.api.nvim_set_current_buf(first)
  child.lua(
    [[
    local snacks, first, second, action = ...
    vim.opt.rtp:prepend(snacks)
    require("snacks").setup({ picker = { enabled = true, ui_select = true, auto_confirm = false } })
    vim.cmd.LouiselmPickFile("tests/mock")
    assert(vim.wait(2000, function()
      local p = Snacks.picker.get()[1]
      return p and p.shown and p:current() and not p:is_active()
    end))
    local picker = Snacks.picker.get()[1]
    vim.g.choice = picker:current().item
    -- Snacks closes synchronously and schedules delivery on the next tick.
    picker:action("confirm")
    vim.api.nvim_set_current_buf(second)
    if action == "stop" then
      for _, entry in ipairs(require("louiselm.session").exit_verdict()) do
        if entry.session:inspect().id == vim.api.nvim_buf_get_name(first):match("louiselm://(.+)") then
          assert(entry.session:dispose())
        end
      end
    end
    if action == "wipe" then vim.api.nvim_buf_delete(first, { force = true }) end
    if action == "dispose" then require("louiselm.ui.chat.command").register() end
    local drained = false
    vim.schedule(function() drained = true end)
    assert(vim.wait(1000, function() return drained end))
  ]],
    { snacks, first, second, action }
  )
  if action == "dispose" then
    MiniTest.expect.equality(child.lua_get('#require("louiselm.session").exit_verdict()'), 0)
    MiniTest.expect.equality(child.lua_get("vim.g.sent == nil"), true)
    return
  end
  MiniTest.expect.equality(child.api.nvim_get_current_buf(), second)
  MiniTest.expect.equality(child.api.nvim_buf_get_lines(second, -2, -1, false)[1] == "> ", true)
  if action == "stop" or action == "wipe" then
    local reason = action == "stop" and "file choice discarded because the Session stopped"
      or "context target Chat buffer is no longer loaded"
    MiniTest.expect.equality(child.lua_get('vim.fn.execute("messages")'):find(reason, 1, true) ~= nil, true)
    return
  end
  MiniTest.expect.equality(submit(child, first) == "Referenced file: " .. child.lua_get("vim.g.choice"), true)
end

return T
