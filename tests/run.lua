-- Only the headless runner requires a complete, successful report.
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local MiniTest = require("mini.test")
local file = nvim.env.LOUISELM_TEST_FILE
local files = file and file ~= "" and { file } or MiniTest.config.collect.find_files()
local cases = MiniTest.collect({
  find_files = function()
    return files
  end,
})
local collected = {}
for _, case in ipairs(cases) do
  collected[case.desc[1]] = true
end
for _, path in ipairs(files) do
  if not collected[path] then
    error("No cases to execute. Empty spec: " .. path)
  end
end

local reporter = MiniTest.gen_reporter.stdout({ quit_on_finish = false })
-- Scheduled Lua errors escape MiniTest's protected calls. v:errmsg also
-- includes ordinary validation messages and errors handled with silent!.
local namespace = nvim.api.nvim_create_namespace("louiselm.test.errors")
local editor_error = false
nvim.ui_attach(namespace, { ext_messages = true, set_cmdheight = false }, function(event, kind, chunks)
  if event == "msg_show" and kind == "lua_error" and not editor_error then
    editor_error = true
    -- This callback may be the last thing to run before an early exit.
    io.stderr:write("Neovim error outside MiniTest: ")
    for _, chunk in ipairs(chunks) do
      io.stderr:write(chunk[2])
    end
    io.stderr:write("\n")
  end
end)
-- A spec can quit before reporter.finish gets to flush queued messages.
nvim.api.nvim_create_autocmd("QuitPre", { command = "redraw" })
local report = reporter.finish
reporter.finish = function()
  nvim.cmd("redraw") -- Flush the last queued msg_show before detaching.
  nvim.ui_detach(namespace)
  report()
  for _, case in ipairs(cases) do
    local state = case.exec and case.exec.state
    if state ~= "Pass" and state ~= "Pass with notes" then
      if not case.exec then
        io.stderr:write("Incomplete test: " .. table.concat(case.desc, " | ") .. "\n")
      end
      nvim.cmd("1cquit")
    end
    -- MiniTest reports a skip as a note. Native CI selects only specs that
    -- must run without notes. The ordinary suite also has timing notes.
    if state == "Pass with notes" and nvim.env.LOUISELM_TEST_NO_NOTES == "1" then
      nvim.cmd("1cquit")
    end
  end
  if editor_error then
    nvim.cmd("1cquit")
  end
  assert(nvim.fn.writefile({ "passed" }, nvim.env.LOUISELM_TEST_RESULT) == 0)
  nvim.cmd("0cquit")
end
MiniTest.execute(cases, { reporter = reporter })
