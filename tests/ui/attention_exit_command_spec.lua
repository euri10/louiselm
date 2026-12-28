local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

local function exit_with_unread_turn(offline)
  -- A long TMPDIR can truncate attention.sock to the handoff directory name.
  -- The child also records turns with sqlite3 -nofollow. macOS symlinks /tmp.
  local tmp = assert(nvim.uv.fs_realpath("/tmp"))
  local root = assert(nvim.uv.fs_mkdtemp(tmp .. "/louiselm-attention-XXXXXX"))
  MiniTest.finally(function()
    assert(nvim.fn.delete(root, "rf") == 0)
  end)
  local workflow = nvim.fs.joinpath(root, "louiselm", "workflow")
  assert(nvim.fn.mkdir(workflow, "p", 448) == 1)
  local capability = nvim.fs.joinpath(workflow, "operator-capability")
  local file = assert(nvim.uv.fs_open(capability, "w", 384))
  assert(nvim.uv.fs_write(file, "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", 0))
  assert(nvim.uv.fs_close(file))
  local ack = nvim.fs.joinpath(root, "upserted")
  local listener = assert(nvim.uv.new_pipe(false))
  local socket = nvim.fs.joinpath(workflow, "attention.sock")
  assert(listener:bind(socket))
  MiniTest.expect.equality(nvim.fn.getftype(socket), "socket")
  local streams, messages, fixture_error = {}, {}, nil
  assert(listener:listen(8, function(err)
    assert(not err)
    local stream = assert(nvim.uv.new_pipe(false))
    assert(listener:accept(stream))
    streams[#streams + 1] = stream
    stream:write(nvim.json.encode({
      type = "snapshot",
      service = { component = "capture", version = "0.9.2", interfaces = { attention = 3 } },
      snapshot = { generation = 1, items = {} },
    }) .. "\n")
    local buffer = ""
    stream:read_start(function(read_error, data)
      if read_error ~= nil then
        if not read_error:match("ECONNRESET") then
          fixture_error = read_error
        end
        return
      end
      if data == nil then
        return
      end
      buffer = buffer .. data
      nvim.schedule(function()
        while true do
          local line = buffer:match("^([^\n]+)\n")
          if line == nil then
            break
          end
          buffer = buffer:sub(#line + 2)
          local message = nvim.json.decode(line)
          messages[#messages + 1] = message
          if message.request_id ~= nil and not stream:is_closing() then
            stream:write(nvim.json.encode({
              type = "mutation_result",
              request_id = message.request_id,
              snapshot = { generation = 1, items = {} },
            }) .. "\n")
          end
          if message.type == "upsert" then
            if offline then
              listener:close()
              stream:close()
            end
            assert(nvim.fn.writefile({ "upserted" }, ack) == 0)
          end
        end
      end)
    end)
  end))
  MiniTest.finally(function()
    for _, stream in ipairs(streams) do
      if not stream:is_closing() then
        stream:close()
      end
    end
    if not listener:is_closing() then
      listener:close()
    end
  end)
  local script = nvim.fs.joinpath(root, "exit.lua")
  assert(nvim.fn.writefile(
    nvim.split(
      [[
vim.opt.rtp:prepend(vim.env.LOUISELM_TEST_ROOT)
local ok = require('louiselm').setup({
  agents = { codex = { provider = 'test-service', command = vim.v.progpath,
    args = { '--headless', '--noplugin', '-u', vim.env.LOUISELM_TEST_ROOT .. '/tests/mock/init.lua',
      '-c', "lua require('louiselm.dev.mock_agent').run()" } } },
  attention = { enabled = true },
})
assert(ok)
vim.cmd('LouiselmChat')
local Sessions = require('louiselm.session')
assert(vim.wait(8000, function()
  local verdict = Sessions.exit_verdict()[1]
  return verdict ~= nil and verdict.session:inspect().status == 'ready'
end))
local session = Sessions.exit_verdict()[1].session
vim.cmd('new')
assert(session:prompt('offline fixture'))
assert(vim.wait(8000, function() return vim.uv.fs_stat(vim.env.LOUISELM_TEST_ACK) ~= nil end),
  'timed out waiting for the turn_ready upsert')
vim.cmd('qa!')
]],
      "\n",
      { plain = true }
    ),
    script
  ) == 0)
  local result
  local process = nvim.system({ nvim.v.progpath, "--headless", "--clean", "-l", script }, {
    text = true,
    env = {
      XDG_STATE_HOME = root,
      LOUISELM_CAPTURE_STATE_DIR = root,
      LOUISELM_TEST_ROOT = nvim.fn.getcwd(),
      LOUISELM_TEST_ACK = ack,
    },
  }, function(value)
    result = value
  end)
  MiniTest.finally(function()
    if result == nil then
      process:kill(15)
    end
  end)
  assert(nvim.wait(15000, function()
    return result ~= nil
  end))
  assert(
    result.code == 0 and result.signal == 0,
    ("child exit %d, signal %d\n%s"):format(result.code, result.signal, result.stderr)
  )
  nvim.wait(50)
  local upsert, after_upsert = nil, false
  for _, message in ipairs(messages) do
    if message.type == "upsert" and message.attention.kind == "turn_ready" then
      upsert, after_upsert = message.attention, true
    elseif after_upsert and message.type == "clear_session_kind" and message.kind == "turn_ready" then
      error("editor exit cleared the unread turn")
    end
  end
  assert(upsert ~= nil)
  local attention = nvim.fs.joinpath(workflow, "attention")
  assert(nvim.uv.fs_lstat(nvim.fs.joinpath(attention, "stopped")) == nil, "editor wrote permanent proof")
  local proof = nvim.fs.joinpath(attention, upsert.source_operation_id .. ".pending")
  MiniTest.expect.equality(nvim.fn.getftype(attention), "dir")
  MiniTest.expect.equality(nvim.fn.getfperm(attention), "rwx------")
  MiniTest.expect.equality(nvim.fn.getfperm(proof), "rw-------")
  local record = nvim.json.decode(table.concat(nvim.fn.readfile(proof), "\n"))
  MiniTest.expect.equality(record.key.subject_id, upsert.subject_id)
  MiniTest.expect.equality(record.key.source_operation_id, upsert.source_operation_id)
  MiniTest.expect.equality(fixture_error, nil)
end

T["editor exit retains an unread turn and queues proof after stopping its Session"] = function()
  exit_with_unread_turn(false)
end

T["editor exit leaves a private handoff when Capture goes offline"] = function()
  exit_with_unread_turn(true)
end

return T
