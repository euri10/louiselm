local MiniTest = require("mini.test")

---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

T["operator can keep or close an unreconciled view without changing its live owner's queue"] = function()
  local child = MiniTest.new_child_neovim()
  local directory = nvim.fn.tempname()
  MiniTest.finally(function()
    child.stop()
    nvim.fn.delete(directory, "rf")
  end)
  child.start({ "--noplugin", "-u", "tests/minimal_init.lua" })
  child.api.nvim_ui_attach(100, 30, { rgb = true })
  child.lua(
    [[
    local directory = ...
    local root = vim.fn.getcwd()
    local api = assert(require("louiselm.session").new({ mock = {
      provider = "test",
      command = vim.v.progpath,
      args = { "--headless", "--noplugin", "-u", root .. "/tests/mock/init.lua", "-c",
        "lua require('louiselm.dev.mock_agent').run()" },
      env = { LOUISELM_MOCK_MODE = "permission" },
    } }, nil, { usage_directory = directory }))
    local original = assert(api:create_session("mock", { cwd = root }))
    assert(vim.wait(10000, function() return original:inspect().status == "ready" end, 10))
    local permission
    original:on(function(event)
      if event.type == "permission_requested" then permission = event end
    end)
    assert(original:prompt("active owner"))
    assert(vim.wait(10000, function() return permission ~= nil end, 10))
    local queued
    assert(original:enqueue("saved for review", function(id) queued = id end))
    assert(vim.wait(10000, function()
      return queued ~= nil and not original:queue_inspect().pending
    end, 10))
    local resumed = assert(api:load_session("mock", original:inspect().acp_session_id, { cwd = root }))
    assert(vim.wait(10000, function() return resumed:inspect().status == "ready" end, 10))
    assert(resumed:queue_inspect().uncertain)
    local chat = assert(require("louiselm.ui.chat").new(api, {
      start_insert_on_switch = false, markdown_highlighting = false,
    }))
    assert(chat:attach(resumed))
    _G.queue_close_test = { api = api, original = original, resumed = resumed, chat = chat,
      id = resumed:inspect().id, revision = original:queue_inspect().revision }
  ]],
    { directory }
  )
  child.type_keys(":lua queue_close_test.chat:close_session()<CR>")
  child.type_keys("k")
  MiniTest.expect.equality(child.lua_get("queue_close_test.chat:buffer(queue_close_test.id) ~= nil"), true)
  child.type_keys(":lua queue_close_test.chat:close_session()<CR>")
  child.type_keys("c")
  child.lua([[
    assert(vim.wait(10000, function()
      return queue_close_test.chat:buffer(queue_close_test.id) == nil
    end, 10), "unreconciled view did not close")
  ]])
  MiniTest.expect.equality(
    child.lua_get([[vim.fn.execute("messages"):find("saved queue disposal is unconfirmed", 1, true) ~= nil]]),
    true
  )
  MiniTest.expect.equality(child.lua_get("queue_close_test.api:get_session(queue_close_test.id) == nil"), true)
  MiniTest.expect.equality(
    child.lua_get("queue_close_test.original:queue_inspect().revision"),
    child.lua_get("queue_close_test.revision")
  )
  MiniTest.expect.equality(
    child.lua_get("queue_close_test.original:queue_inspect().entries[1].display_text"),
    "saved for review"
  )
  MiniTest.expect.equality(child.lua_get("queue_close_test.original:inspect().status"), "waiting_permission")
end

return T
