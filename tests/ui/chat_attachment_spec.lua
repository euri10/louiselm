local MiniTest = require("mini.test")
local T = MiniTest.new_set()

-- A fresh editor makes the first Session id and the next buffer number predictable.
local function editor()
  local child = MiniTest.new_child_neovim()
  MiniTest.finally(function()
    child.lua([[
      chat:dispose()
      local done
      assert(api:dispose(function(ok) done = ok end))
      assert(vim.wait(6000, function() return done end, 5))
    ]])
    child.stop()
  end)
  child.start({ "--noplugin", "-u", "NONE", "-i", "NONE" })
  child.lua([[
    vim.opt.rtp:prepend(vim.fn.getcwd())
    api = assert(require("louiselm.session").new({
      mock = { provider = "test", command = "python3",
        args = { "tests/mock/shared_delegation.py", vim.fn.tempname() } },
    }))
    chat = assert(require("louiselm.ui.chat").new(api))
    function ready_pid(session)
      assert(vim.wait(6000, function() return session:inspect().status == "ready" end, 5))
      return assert(tonumber(session:inspect().acp_session_id:match("^(%d+)%-")))
    end
  ]])
  return child
end

T["reserved names"] = MiniTest.new_set({ parametrize = { { 0 }, { 1 }, { 2 }, { 5 } } })
T["reserved names"]["only the new buffer takes a free name"] = function(count)
  local child = editor()
  child.lua(
    [[
    local count = ...
    local base = "louiselm://session-1"
    local names = {}
    for i = 1, count do
      local name = i == 1 and base or base .. "/view-" .. (count + i)
      local buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_name(buf, name)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "keep " .. i })
      if count == 5 and i == 3 then
        vim.api.nvim_buf_delete(buf, { unload = true })
      end
      names[buf] = name
    end
    local session = assert(chat:new_session("mock"))
    ready_pid(session)
    local buf = chat:buffer()
    assert(buf == count + 2 and buf == vim.api.nvim_get_current_buf())
    assert(vim.api.nvim_buf_get_name(buf) == (count == 0 and base or base .. "/view-" .. (2 * count + 1)))
    assert(vim.fn.getline("$") == "> " and #api:list_sessions() == 1)
    for old, name in pairs(names) do
      assert(vim.api.nvim_buf_get_name(old) == name)
      if count == 5 and old == 4 then
        assert(not vim.api.nvim_buf_is_loaded(old))
      else
        assert(vim.api.nvim_buf_get_lines(old, 0, 1, false)[1] == "keep " .. (old - 1))
      end
    end
  ]],
    { count }
  )
end

T["failed attachment"] = MiniTest.new_set({
  parametrize = {
    { "BufFilePost", false },
    { "BufEnter", false },
    { "BufFilePost", true },
    { "BufEnter", true },
    { "BufEnter", false, true },
  },
})
T["failed attachment"]["undoes only the current attempt"] = function(event, existing, repeat_error)
  local child = editor()
  child.lua(
    [[
    local event, existing, repeat_error = ...
    local first = assert(chat:new_session("mock"))
    local first_pid = ready_pid(first)
    local buf = chat:buffer()
    vim.api.nvim_buf_set_lines(buf, -2, -1, false, { "> keep this draft" })
    local before = vim.api.nvim_list_bufs()
    local target = existing and assert(api:create_session("mock"))
    local pid = target and ready_pid(target)
    local listeners = target and vim.tbl_count(target.emitter.listeners)
    local hook = vim.api.nvim_create_autocmd(event, {
      pattern = repeat_error and "louiselm://*" or "louiselm://session-2",
      callback = function()
        pid = pid or ready_pid(assert(api:get_session("session-2")))
        error("private fixture text")
      end,
    })
    local result, err
    if existing then
      result, err = chat:attach(target)
    else
      result, err = chat:new_session("mock")
    end
    vim.api.nvim_del_autocmd(hook)
    assert(pid and not result and err:find("Chat") and not err:find("private fixture text"))
    assert(vim.deep_equal(vim.api.nvim_list_bufs(), before))
    assert(chat:buffer() == buf and vim.api.nvim_get_current_buf() == buf)
    assert(vim.fn.getline("$") == "> keep this draft" and vim.uv.kill(first_pid, 0) == 0)
    assert(chat:buffer("session-2") == nil and #chat.view_order == 1)
    assert(chat.decisions.chat_owners == 1 and chat.decisions.suspended == nil)
    if existing then
      assert(#api:list_sessions() == 2 and vim.uv.kill(pid, 0) == 0)
      assert(vim.tbl_count(target.emitter.listeners) == listeners)
      assert(chat:attach(target))
      assert(chat:buffer() ~= buf and ready_pid(target) == pid)
    else
      assert(vim.wait(6000, function()
        return #api:list_sessions() == 1 and vim.uv.kill(pid, 0) == nil
      end, 5))
    end
  ]],
    { event, existing, repeat_error }
  )
end

return T
