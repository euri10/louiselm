-- Linux, from the project root. See README.md for the command and memory limit.
---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim
nvim.opt.rtp:prepend(nvim.fn.getcwd())
local Session = require("louiselm.session")
local Chat = require("louiselm.ui.chat")
local enabled = arg[1] ~= "plain"
local start = nvim.uv.hrtime()
local function elapsed()
  return math.floor((nvim.uv.hrtime() - start) / 1000000)
end

local function memory(pid)
  local fields = {}
  for _, line in ipairs(nvim.fn.readfile("/proc/" .. pid .. "/smaps_rollup")) do
    local name, kb = line:match("^(Pss%w*_%w+):%s+(%d+)")
    if name then
      fields[name] = tonumber(kb)
    end
  end
  return { anon_kib = assert(fields.Pss_Anon), file_kib = assert(fields.Pss_File) }
end

local function run(cycle)
  local report = { cycle = cycle, markdown = enabled }
  local function take(phase)
    report[phase] = memory("self")
    report[phase].lua_kib = math.floor(collectgarbage("count"))
    report[phase].ms = elapsed()
  end
  take("empty")
  local directory = nvim.fn.tempname()
  local api = assert(Session.new({
    mock = {
      command = nvim.v.progpath,
      provider = "test",
      args = {
        "--headless",
        "--noplugin",
        "-i",
        "NONE",
        "-u",
        "tests/mock/init.lua",
        "-c",
        "luafile docs/performance/editor-memory-20261215/agent.lua",
      },
    },
  }, nil, { usage_directory = directory }))
  local chat = assert(Chat.new(api, { markdown_highlighting = enabled, start_insert_on_switch = false }))
  local last, worst, stopped = elapsed(), 0, false
  local function beat()
    if not stopped then
      local now = elapsed()
      worst = math.max(worst, now - last)
      last = now
      nvim.defer_fn(beat, 10)
    end
  end
  beat()
  take("registered")
  local main = assert(api:load_session("mock", "saved-" .. cycle))
  assert(chat:attach(main))
  local function wait_for(predicate)
    assert(nvim.wait(15000, predicate, 5), "test operation timed out")
  end
  wait_for(function()
    return main:inspect().status == "ready"
  end)
  local buf = assert(chat:buffer())
  local function flush()
    nvim.cmd("redraw")
    nvim.wait(50)
  end
  flush()
  assert(nvim.api.nvim_buf_line_count(buf) > 120)
  local full = 0
  for _, entry in ipairs(main.transcript.entries) do
    if entry.kind == "tool_call" and entry.raw and entry.raw.title and #entry.raw.title > 1100 then
      full = full + 1
    end
  end
  assert(full == 120, "lost tool data")
  take("replayed")
  report.render_bytes = nvim.api.nvim_buf_get_offset(buf, nvim.api.nvim_buf_line_count(buf))
  local worker = assert(api:create_session("mock", { delegated = true }))
  assert(chat:attach(worker, { background = true }))
  wait_for(function()
    return worker:inspect().status == "ready"
  end)

  for _ = 1, 5 do
    local count = 0
    local function done(result, err)
      assert(result and result.stopReason == "end_turn", err)
      count = count + 1
    end
    assert(main:prompt("main", done))
    assert(worker:prompt("worker", done))
    wait_for(function()
      return count == 2
    end)
    flush()
  end
  stopped = true
  report.worst_tick_ms = worst
  local main_process = assert(main.client).transport
  local worker_process = assert(worker.client).transport
  report.main_agent = memory(assert(rawget(main_process.handle, "pid")))
  report.worker_agent = memory(assert(rawget(worker_process.handle, "pid")))
  take("active")
  assert(chat:dispose())
  local disposed, recorded
  assert(api:dispose(function(ok, err)
    assert(ok, err)
    disposed = true
  end))
  api:flush_recording(function(err)
    assert(not err)
    recorded = true
  end)
  wait_for(function()
    return disposed and recorded and main_process.exited and worker_process.exited
  end)
  assert(#api:list_sessions() == 0)
  nvim.fn.delete(directory, "rf")
  nvim.wait(50)
  take("disposed")
  return report
end
for cycle = 1, 2 do
  print(nvim.json.encode(run(cycle)))
end
