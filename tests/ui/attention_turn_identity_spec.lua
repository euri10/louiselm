local MiniTest = require("mini.test")
local Attention = require("louiselm.ui.attention")
local AttentionPaste = require("louiselm.ui.attention_paste")

---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

T["first turns in separate Session incarnations have different Attention keys"] = function()
  require("needs_linux")("boot ID from /proc")
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(root, "p", 448) == 1)
  local capability_path = nvim.fs.joinpath(root, "operator-capability")
  local fd = assert(nvim.uv.fs_open(capability_path, "w", 384))
  assert(nvim.uv.fs_write(fd, "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", 0))
  assert(nvim.uv.fs_close(fd))

  local listener = assert(nvim.uv.new_pipe(false))
  local socket_path = nvim.fs.joinpath(root, "attention.sock")
  assert(listener:bind(socket_path))
  local streams, upserts, errors = {}, {}, {}
  assert(listener:listen(8, function(err)
    assert(not err)
    local stream = assert(nvim.uv.new_pipe(false))
    assert(listener:accept(stream))
    streams[#streams + 1] = stream
    stream:write(nvim.json.encode({
      type = "snapshot",
      local_turn = true,
      service = { component = "capture", version = "0.9.2", interfaces = { attention = 3 } },
      snapshot = { generation = 1, items = {} },
    }) .. "\n")
    local buffer = ""
    stream:read_start(function(read_error, data)
      if read_error ~= nil or data == nil then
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
          if message.type == "upsert" then
            upserts[#upserts + 1] = message
          end
          if message.request_id ~= nil and not stream:is_closing() then
            stream:write(nvim.json.encode({
              type = "mutation_result",
              request_id = message.request_id,
              snapshot = { generation = 1, items = {} },
            }) .. "\n")
          end
        end
      end)
    end)
  end))
  local paste = AttentionPaste.new()
  local attention = assert(Attention.new({
    socket_path = socket_path,
    capability_path = capability_path,
    paste_dispatcher = paste,
    schedule = function() end,
    on_error = function(message)
      errors[#errors + 1] = message
    end,
  }))
  MiniTest.finally(function()
    attention:dispose()
    paste:dispose()
    for _, stream in ipairs(streams) do
      if not stream:is_closing() then
        stream:close()
      end
    end
    if not listener:is_closing() then
      listener:close()
    end
    nvim.fn.delete(root, "rf")
  end)

  local first = {
    status = "ready",
    agent = "codex",
    working_dir = root,
    acp_session_id = "same-session",
    current_turn = 1,
    unread_turn_id = string.rep("a", 32),
  }
  local second = nvim.deepcopy(first)
  second.unread_turn_id = string.rep("b", 32)
  attention:turn_done(first)
  attention:turn_done(second)
  assert(nvim.wait(1000, function()
    return #upserts == 2 or #errors > 0
  end))
  MiniTest.expect.equality(errors, {})
  MiniTest.expect.equality(#upserts, 2)
  assert(upserts[1].attention.source_operation_id ~= upserts[2].attention.source_operation_id)
  local boot = nvim.fn.readfile("/proc/sys/kernel/random/boot_id")[1]
  for i = 1, 2 do
    MiniTest.expect.equality(upserts[i].local_turn, { agent = "codex", working_dir = root, boot = boot })
    MiniTest.expect.equality(upserts[i].attention.boot, nil)
  end
end

T["editor exit retains unread turns and records only successful stops"] = function()
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(root, "p", 448) == 1)
  local capability_path = nvim.fs.joinpath(root, "operator-capability")
  local fd = assert(nvim.uv.fs_open(capability_path, "w", 384))
  assert(nvim.uv.fs_write(fd, "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", 0))
  assert(nvim.uv.fs_close(fd))
  local socket_path = nvim.fs.joinpath(root, "attention.sock")
  local listener = assert(nvim.uv.new_pipe(false))
  assert(listener:bind(socket_path))
  local streams, messages = {}, {}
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
      if read_error ~= nil or data == nil then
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
        end
      end)
    end)
  end))
  local paste = AttentionPaste.new()
  local attention = assert(Attention.new({
    socket_path = socket_path,
    capability_path = capability_path,
    state_root = root,
    paste_dispatcher = paste,
    schedule = function() end,
  }))
  MiniTest.finally(function()
    attention:dispose()
    paste:dispose()
    for _, stream in ipairs(streams) do
      if not stream:is_closing() then
        stream:close()
      end
    end
    if not listener:is_closing() then
      listener:close()
    end
    nvim.fn.delete(root, "rf")
  end)
  local state = {
    status = "ready",
    agent = "codex",
    working_dir = root,
    acp_session_id = "exit-session",
    unread_turn_id = string.rep("a", 32),
  }
  attention:turn_done(state)
  assert(nvim.wait(1000, function()
    return #messages >= 3
  end))
  local upsert
  for _, message in ipairs(messages) do
    if message.type == "upsert" then
      MiniTest.expect.equality(message.local_turn, nil) -- Installed v3 receiver without the extension.
      upsert = message.attention
    end
  end
  assert(upsert ~= nil)
  local process_exited = false
  local session = {
    inspect = function()
      return state
    end,
    attention_stop_verified = function()
      return process_exited
    end,
  }
  local verdicts = { { session = session, unread_turn_id = state.unread_turn_id } }
  attention:begin_exit()
  local directory = nvim.fs.joinpath(root, "louiselm", "workflow", "attention")
  local proof_path = nvim.fs.joinpath(directory, upsert.source_operation_id .. ".pending")
  assert(not attention:end_exit(verdicts, false))
  assert(nvim.uv.fs_lstat(proof_path) == nil)
  assert(not attention:end_exit(verdicts, true))
  assert(nvim.uv.fs_lstat(proof_path) == nil)
  state.status = "disposed"
  state.unread_turn_id = nil
  attention:session_disposed(state.acp_session_id)
  assert(not attention:end_exit(verdicts, true))
  assert(nvim.uv.fs_lstat(proof_path) == nil)
  process_exited = true
  assert(nvim.fn.mkdir(directory, "p", 448) == 1)
  assert(nvim.uv.fs_chmod(directory, 493))
  local saved, err = attention:end_exit(verdicts, true)
  MiniTest.expect.equality({ saved, err }, { false, "Session stop directory is not private" })
  assert(nvim.uv.fs_lstat(proof_path) == nil)
  assert(nvim.uv.fs_chmod(directory, 448))
  assert(attention:end_exit(verdicts, true))
  nvim.wait(20)
  local clears = 0
  for _, message in ipairs(messages) do
    if message.type == "clear_session_kind" and message.kind == "turn_ready" then
      clears = clears + 1
    end
  end
  -- The only earlier clear came from beginning this turn, before its upsert.
  MiniTest.expect.equality(clears, 1)
  local proof = nvim.json.decode(table.concat(nvim.fn.readfile(proof_path), "\n"))
  MiniTest.expect.equality(proof.key.subject_id, state.acp_session_id)
  MiniTest.expect.equality(proof.key.source_operation_id, upsert.source_operation_id)
  MiniTest.expect.equality(proof.agent, state.agent)
  MiniTest.expect.equality(proof.working_dir, root)
  state.agent = "replacement"
  local replaced, failure = attention:end_exit(verdicts, true)
  assert(not replaced and failure and failure:match("EEXIST"))
  MiniTest.expect.equality(nvim.json.decode(table.concat(nvim.fn.readfile(proof_path), "\n")), proof)
end

return T
