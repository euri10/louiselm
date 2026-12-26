local MiniTest = require("mini.test")
local T = MiniTest.new_set()
local eq = MiniTest.expect.equality
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim

local function wait_for(predicate)
  assert(nvim.wait(5000, predicate, 5), "monthly reminder did not settle")
end

local function fixture()
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(root, "p", 448) == 1)
  local f = { root = root, month = "2027-01", offers = {}, launches = {}, editors = {}, errors = {} }
  f.tool = root .. "/fake"
  nvim.fn.writefile({ "#!/bin/sh", 'test "$*" = "index --all" || exit 99', "exit 0" }, f.tool)
  assert(nvim.fn.setfperm(f.tool, "rwx------") == 1)
  MiniTest.finally(function()
    for _, editor in ipairs(f.editors) do
      editor.dispose()
    end
    nvim.fn.delete(root, "rf")
  end)
  function f.open()
    local editor = require("louiselm.ui.monthly_usage").new("mock", function(request, hooks)
      assert(not nvim.in_fast_event())
      f.launches[#f.launches + 1] = { request = request, hooks = hooks }
      if f.control then
        return f.control:request(request, hooks)
      end
      return true
    end, {
      directory = root,
      month = function()
        return f.month
      end,
      interactive = function()
        return true
      end,
      tool = f.tool,
      timeout = f.timeout,
      echo = function(line)
        assert(not nvim.in_fast_event())
        f.offers[#f.offers + 1] = line
      end,
      select = function(items, _, callback)
        eq(items, { "No", "Yes" })
        f.answer = callback
      end,
      warn = function(message)
        f.errors[#f.errors + 1] = message
      end,
    })
    f.editors[#f.editors + 1] = editor
    return editor
  end
  return f
end

T["first month, concurrent offers, No, ignore and January rollover"] = function()
  local f = fixture()
  local a, b = f.open(), f.open()
  a.check()
  eq(#f.offers, 0)
  f.month = "2027-02"
  a.check()
  b.check()
  wait_for(function()
    return #f.offers == 1 and not a.busy() and not b.busy()
  end)
  eq(f.offers, { "Usage for 2027-01? :LouiselmReport" })
  a.choose()
  b.choose()
  f.answer("No")
  wait_for(function()
    return not a.busy() and not b.busy()
  end)
  local c = f.open()
  c.check()
  wait_for(function()
    return not c.busy()
  end)
  eq(#f.offers, 1)
  f.month = "2027-12"
  c.check()
  wait_for(function()
    return #f.offers == 2
  end)
  c.choose()
  f.answer(nil)
  f.month = "2028-01"
  c.check()
  wait_for(function()
    return #f.offers == 3
  end)
  eq(f.offers[3], "Usage for 2027-12? :LouiselmReport")
  eq(#f.launches, 0)
  eq(f.errors, {})
end

local function accept(f)
  local editor = f.open()
  f.month = "2027-02"
  editor.check()
  wait_for(function()
    return #f.offers == 1
  end)
  editor.choose()
  f.answer("Yes")
  return editor
end

T["Yes survives interrupted startup, only one recovery can submit"] = function()
  local f = fixture()
  local a = accept(f)
  wait_for(function()
    return #f.launches == 1
  end)
  a.dispose()
  local b, c = f.open(), f.open()
  b.check()
  c.check()
  wait_for(function()
    return #f.launches == 2
  end)
  local sent = 0
  local function count(ok)
    if ok then
      sent = sent + 1
    end
  end
  f.launches[1].hooks.ready(count)
  f.launches[2].hooks.ready(count)
  wait_for(function()
    return not b.busy() and not c.busy()
  end)
  local d = f.open()
  d.check()
  wait_for(function()
    return not d.busy()
  end)
  eq(sent, 1)
  eq(#f.launches, 2)
  eq(#f.offers, 1)
  eq(nvim.fn.getfperm(f.root .. "/monthly.sqlite3"), "rw-------")
  eq(f.errors, {})
end

for name, script in pairs({
  ["succeeded"] = "exit 0",
  ["partial (exit 4)"] = "exit 4",
  ["failed (exit 9)"] = "exit 9",
  ["failed (louiselm-usage unavailable)"] = "missing",
  ["timed out"] = "exec sleep 10",
}) do
  T["refresh reports " .. name .. " without leaking tool output"] = function()
    local f = fixture()
    if script == "missing" then
      f.tool = f.root .. "/absent"
    else
      nvim.fn.writefile({ "#!/bin/sh", 'test "$*" = "index --all" || exit 99', "echo SECRET >&2", script }, f.tool)
    end
    f.timeout = script == "exec sleep 10" and 100 or 3000
    local a = accept(f)
    wait_for(function()
      return #f.launches == 1
    end)
    local prompt = f.launches[1].request.prompt
    assert(prompt:find("refresh result: " .. name .. ".", 1, true), prompt)
    assert(not prompt:find("SECRET"))
    f.launches[1].hooks.ready(function(ok)
      assert(ok)
    end)
    wait_for(function()
      return not a.busy()
    end)
    eq(f.errors, {})
  end
end

T["unset, invalid Agent and headless setup"] = function()
  local plugin = require("louiselm")
  MiniTest.finally(function()
    assert(plugin.setup({}))
  end)
  assert(plugin.setup({}))
  local ok, report = plugin.setup({ monthly_usage = "absent" })
  eq(ok, false)
  assert(report)
  assert(report.text:find("configured Agent", 1, true), report.text)
  local errors = require("louiselm.schema").validate(require("louiselm.config").schema, { monthly_usage = true })
  eq({ errors[1].path, errors[1].type }, { "monthly_usage", "wrong_type" })
  local config = { monthly_usage = "mock", agents = { mock = { command = "unused", provider = "test" } } }
  assert(plugin.setup(config))
  assert(plugin.setup(config))
  nvim.cmd("LouiselmReport")
  eq(nvim.uv.fs_stat(require("louiselm.paths").state() .. "/reports"), nil)
end

T["mock child receives the dated brief after a failed refresh without taking focus"] = function()
  local root = nvim.fn.getcwd()
  local f = fixture()
  nvim.fn.writefile({ "#!/bin/sh", "exit 8" }, f.tool)
  local api = assert(require("louiselm.session").new({
    mock = {
      provider = "test-service",
      command = nvim.v.progpath,
      args = {
        "--headless",
        "--noplugin",
        "-i",
        "NONE",
        "--cmd",
        "set runtimepath^=" .. nvim.fn.fnameescape(root),
        "-u",
        root .. "/tests/mock/init.lua",
        "-c",
        "lua require('louiselm.dev.mock_agent').run()",
      },
    },
  }))
  MiniTest.finally(function()
    api:dispose()
  end)
  local chat = assert(require("louiselm.ui.chat").new(api, { agents = { "mock" } }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local control = require("louiselm.ui.session_control").new(api, function(session)
    assert(chat:attach(session, { background = true }))
    return chat:buffer(session:inspect().id)
  end)
  MiniTest.finally(function()
    control:dispose()
  end)
  f.control = control
  local win, buf = nvim.api.nvim_get_current_win(), nvim.api.nvim_get_current_buf()
  accept(f)
  wait_for(function()
    return #f.launches == 1
  end)
  local req = f.launches[1].request
  local state
  wait_for(function()
    state = assert(control:request({ action = "inspect", id = req.id, result = true }))
    return state.phase == "completed" or state.phase == "failed"
  end)
  eq(state.phase, "completed")
  eq(state.admission, "dispatched")
  eq(state.result.text, req.prompt)
  for _, term in ipairs({
    "2027-01 UTC",
    "failed (exit 8)",
    "louiselm-usage-reflect",
    "only aggregates",
    "at most three",
    "last month's actions",
    "comparison",
    "unknowns",
  }) do
    assert(req.prompt:find(term, 1, true), term)
  end
  eq(nvim.api.nvim_get_current_win(), win)
  eq(nvim.api.nvim_get_current_buf(), buf)
end

T["late and repeated answers cannot resurrect an offer"] = function()
  local f = fixture()
  local a = f.open()
  f.month = "2027-02"
  a.check()
  wait_for(function()
    return #f.offers == 1
  end)
  a.choose()
  f.answer("No")
  f.answer("Yes")
  eq(a.busy(), false)
  f.month = "2027-03"
  a.check()
  wait_for(function()
    return #f.offers == 2
  end)
  a.choose()
  a.dispose()
  f.answer("Yes")
  eq(a.busy(), false)
  eq(#f.launches, 0)
end

T["unsafe or damaged state refuses launch"] = function()
  local f = fixture()
  local db = f.root .. "/monthly.sqlite3"
  nvim.fn.writefile({ "invalid database" }, db)
  assert(nvim.fn.setfperm(db, "rw-r--r--") == 1)
  local a = f.open()
  f.month = "2027-02"
  a.check()
  wait_for(function()
    return #f.errors == 1
  end)
  assert(f.errors[1]:find("private state"))
  assert(nvim.fn.setfperm(db, "rw-------") == 1)
  a.check()
  wait_for(function()
    return #f.errors == 2
  end)
  assert(f.errors[2]:find("update monthly usage state"))
  eq(#f.offers, 0)
  eq(#f.launches, 0)
end

T["only bounded suggestions reach the following month"] = function()
  local f = fixture()
  local a = accept(f)
  wait_for(function()
    return #f.launches == 1
  end)
  local hooks = f.launches[1].hooks
  hooks.ready(function(ok)
    assert(ok)
    hooks.finish(
      "completed",
      "PRIVATE\nTry: " .. string.rep("x", 161) .. "\nTry: don't replay\nTry: two\nTry: three\nTry: four"
    )
  end)
  local db = f.root .. "/monthly.sqlite3"
  wait_for(function()
    return nvim
      .system({ "sqlite3", "-readonly", "-init", "/dev/null", db, "select actions from reports;" })
      :wait().stdout
      :find("three")
  end)
  f.month = "2027-03"
  a.check()
  wait_for(function()
    return #f.offers == 2
  end)
  a.choose()
  f.answer("Yes")
  wait_for(function()
    return #f.launches == 2
  end)
  local prompt = f.launches[2].request.prompt
  assert(prompt:find("don't replay", 1, true) and prompt:find("three"))
  assert(not prompt:find("PRIVATE") and not prompt:find("four") and not prompt:find("xxxx"))
  f.launches[2].hooks.ready(function(ok)
    assert(ok)
  end)
  wait_for(function()
    return not a.busy()
  end)
end

T["hard exit during refresh rolls back only the claim"] = function()
  local f = fixture()
  nvim.fn.writefile({ "#!/bin/sh", 'touch "$0.running"', "exec sleep 1" }, f.tool)
  local exited
  local child = nvim.system({
    nvim.v.progpath,
    "--headless",
    "-i",
    "NONE",
    "-u",
    "NONE",
    "--noplugin",
    "--cmd",
    "set runtimepath^=" .. nvim.fn.fnameescape(nvim.fn.getcwd()),
    "-c",
    [[lua local editor; editor=require("louiselm.ui.monthly_usage").new("mock",function() error("too late") end,{directory=vim.env.TEST_REPORT,tool=vim.env.TEST_REPORT.."/fake",month=function() return "2027-02" end,interactive=function() return true end,echo=function() vim.schedule(function() editor.choose() end) end,select=function(_,_,cb) cb("Yes") end}); editor.check()]],
  }, { env = { TEST_REPORT = f.root }, cwd = nvim.fn.getcwd(), timeout = 10000 }, function()
    exited = true
  end)
  MiniTest.finally(function()
    if not child:is_closing() then
      child:kill(9)
    end
  end)
  wait_for(function()
    return nvim.uv.fs_stat(f.tool .. ".running") ~= nil
  end)
  child:kill(9)
  wait_for(function()
    return exited
  end)
  f.month = "2027-02"
  local b, c = f.open(), f.open()
  b.check()
  c.check()
  wait_for(function()
    return #f.launches == 1
  end)
  f.launches[1].hooks.ready(function(ok)
    assert(ok)
  end)
  wait_for(function()
    return not b.busy() and not c.busy()
  end)
  eq(#f.launches, 1)
  eq(#f.offers, 0)
  eq(f.errors, {})
end

return T
