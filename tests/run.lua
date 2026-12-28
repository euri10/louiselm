-- Only the headless runner requires a complete, successful report.
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local MiniTest = require("mini.test")
local file = nvim.env.LOUISELM_TEST_FILE or ""
local files = file ~= "" and { file } or MiniTest.config.collect.find_files()
local isolated = nvim.env.LOUISELM_TEST_ISOLATE == "1"
local result = nvim.env.LOUISELM_TEST_RESULT

local function pass()
  assert(nvim.fn.writefile({ "passed" }, result) == 0)
  nvim.cmd("0cquit")
end

if isolated and file == "" then
  assert(#files > 0, "No specs found")
  local totals = { passed = 0, skipped = 0, failed = 0 }
  local file_failures = 0
  for _, path in ipairs(files) do
    io.stdout:write(path, "\n")
    io.stdout:flush()
    local progress = nvim.fn.tempname()
    -- Repeat the exact headless invocation with a single file and a private
    -- report. This parent never sources a spec.
    local child = nvim
      .system(nvim.v.argv, {
        cwd = nvim.fn.getcwd(),
        env = { LOUISELM_TEST_FILE = path, LOUISELM_TEST_RESULT = progress },
        text = true,
      })
      :wait()
    io.stdout:write(child.stdout or "")
    io.stderr:write(child.stderr or "")
    local lines = nvim.fn.filereadable(progress) == 1 and nvim.fn.readfile(progress) or {}
    local count, failed = 0, false
    for _, line in ipairs(lines) do
      if totals[line] then
        totals[line] = totals[line] + 1
        count = count + 1
        failed = failed or line == "failed"
      end
    end
    local last = lines[#lines] or ""
    if child.signal ~= 0 or child.code ~= (failed and 1 or 0) or last ~= "complete " .. count then
      file_failures = file_failures + 1
      local active = last:match("^running (.*)")
      if active then
        totals.failed = totals.failed + 1
      end
      local reason = last:match("^complete ") and "inconsistent test report" or "Neovim exited before the test report"
      if last ~= "invalid" then
        io.stderr:write(
          ("FAIL in %s: %s (exit %d, signal %d)\n"):format(active or path, reason, child.code, child.signal)
        )
      end
    end
  end
  local run = totals.passed + totals.skipped + totals.failed
  local summary = "Cases: run %d, passed %d, skipped %d, failed %d, file failures %d.\n"
  io.stdout:write(summary:format(run, totals.passed, totals.skipped, totals.failed, file_failures))
  if totals.failed > 0 or file_failures > 0 then
    nvim.cmd("1cquit")
  end
  pass()
end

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

local function record(line)
  assert(nvim.fn.writefile({ line }, result, "aS") == 0)
end

local reporter = MiniTest.gen_reporter.stdout({ quit_on_finish = false })
if isolated then
  -- stdout() defers all diagnostics until finish. Save each case immediately
  -- so a later exit in this same file cannot erase its results.
  local active, name
  reporter.update = function(index)
    local case = cases[index]
    if active ~= index then
      active = index
      name = table.concat(case.desc, " | ")
      if #case.args > 0 then
        name = name .. " " .. nvim.inspect(case.args, { newline = "", indent = "" })
      end
      record("running " .. name)
    end
    local exec = case.exec
    if exec.state:match("^Executing") then
      return
    end
    local outcome = "passed"
    for _, note in ipairs(exec.notes) do
      io.stderr:write("NOTE in ", name, ": ", note, "\n")
      -- MiniTest stores skips and ordinary timing notes in the same list.
      if note:match("^Skipped%. ") then
        outcome = "skipped"
      end
    end
    for _, failure in ipairs(exec.fails) do
      io.stderr:write("FAIL in ", name, ": ", failure, "\n")
      outcome = "failed"
    end
    record(outcome)
  end
end
-- Scheduled Lua errors escape MiniTest's protected calls. v:errmsg also
-- includes ordinary validation messages and errors handled with silent!.
local namespace = nvim.api.nvim_create_namespace("louiselm.test.errors")
local editor_error = false
nvim.ui_attach(namespace, { ext_messages = true, set_cmdheight = false }, function(event, kind, chunks)
  if event == "msg_show" and kind == "lua_error" and (isolated or not editor_error) then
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
  if not isolated then
    report()
  end
  local failed, invalid = false, editor_error
  for _, case in ipairs(cases) do
    local state = case.exec and case.exec.state
    if state == "Fail" or state == "Fail with notes" then
      failed = true
    elseif state ~= "Pass" and state ~= "Pass with notes" then
      io.stderr:write("Incomplete test: " .. table.concat(case.desc, " | ") .. "\n")
      invalid = true
    elseif state == "Pass with notes" and nvim.env.LOUISELM_TEST_NO_NOTES == "1" then
      io.stderr:write("Notes forbidden: " .. table.concat(case.desc, " | ") .. "\n")
      invalid = true
    end
  end
  if isolated then
    record(invalid and "invalid" or "complete " .. #cases)
    nvim.cmd((invalid or failed) and "1cquit" or "0cquit")
  elseif invalid or failed then
    nvim.cmd("1cquit")
  else
    pass()
  end
end
MiniTest.execute(cases, { reporter = reporter })
