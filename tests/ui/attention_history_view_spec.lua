local MiniTest = require("mini.test")

---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

local session_id = "11111111-2222-4333-8444-555555555555"
local ready = {
  subject_kind = "session",
  subject_id = session_id,
  kind = "turn_ready",
  source_operation_id = "8ffc0e0c-2d0b-41c2-acc5-3adb34f2efce",
  created_at_ms = 1796453601000,
}

local function frame(timestamp, direction, payload)
  return nvim.json.encode({
    timestamp = timestamp,
    session_id = session_id,
    kind = "frame",
    direction = direction,
    payload = payload,
  })
end

local function write(path, bytes)
  local fd = assert(nvim.uv.fs_open(path, "w", 384))
  assert(nvim.uv.fs_write(fd, bytes, 0))
  assert(nvim.uv.fs_close(fd))
end

T["shows a recorded result before clearing its exact Attention item"] = function()
  local root = nvim.fn.tempname()
  local history_root = nvim.fs.joinpath(root, "sessions")
  assert(nvim.fn.mkdir(nvim.fs.joinpath(history_root, session_id), "p", 448) == 1)
  MiniTest.finally(function()
    nvim.fn.delete(root, "rf")
  end)
  local log = {
    frame("2026-12-05T06:53:20.000Z", "client_to_agent", {
      jsonrpc = "2.0",
      id = 4,
      method = "session/prompt",
      params = { sessionId = session_id },
    }),
    frame("2026-12-05T06:53:20.900Z", "agent_to_client", {
      jsonrpc = "2.0",
      method = "session/update",
      params = {
        sessionId = session_id,
        update = {
          sessionUpdate = "agent_message_chunk",
          messageId = "final",
          content = { type = "text", text = "Final answer." },
        },
      },
    }),
    frame("2026-12-05T06:53:21.500Z", "agent_to_client", {
      jsonrpc = "2.0",
      id = 4,
      result = { stopReason = "end_turn" },
    }),
  }
  local log_path = nvim.fs.joinpath(history_root, session_id, "log.jsonl")
  local original_log = table.concat(log, "\n") .. "\n"
  write(log_path, original_log)
  local capability_path = nvim.fs.joinpath(root, "operator-capability")
  write(capability_path, "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")

  local socket_path = nvim.fs.joinpath(root, "attention.sock")
  local listener = assert(nvim.uv.new_pipe(false))
  assert(listener:bind(socket_path))
  local streams, requests, displayed, fixture_error = {}, {}, nil, nil
  local change_on_writer, changed = false, false
  local view
  assert(listener:listen(8, function(err)
    assert(not err)
    local stream = assert(nvim.uv.new_pipe(false))
    assert(listener:accept(stream))
    streams[#streams + 1] = stream
    if change_on_writer then
      change_on_writer, changed = false, true
      write(log_path, original_log .. "{}\n")
    end
    stream:write(nvim.json.encode({
      type = "snapshot",
      service = { component = "capture", version = "0.9.2", interfaces = { attention = 3 } },
      snapshot = { generation = 4, items = { ready } },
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
        local line = buffer:match("^([^\n]+)\n")
        if line == nil then
          return
        end
        buffer = buffer:sub(#line + 2)
        local message = nvim.json.decode(line)
        if message.type == "clear_seen" then
          requests[#requests + 1] = message
          displayed = nvim.api.nvim_buf_get_lines(view.buffer, 0, -1, false)
          stream:write(nvim.json.encode({
            type = "mutation_result",
            request_id = message.request_id,
            snapshot = { generation = 5, items = {} },
          }) .. "\n")
        end
      end)
    end)
  end))
  MiniTest.finally(function()
    if view ~= nil then
      view:dispose()
    end
    for _, stream in ipairs(streams) do
      if not stream:is_closing() then
        stream:close()
      end
    end
    if not listener:is_closing() then
      listener:close()
    end
  end)

  view = assert(require("louiselm.ui.attention_view").open(socket_path, {
    agent_names = { "codex" },
    history_root = history_root,
    capability_path = capability_path,
  }))
  assert(nvim.wait(1000, function()
    return table.concat(nvim.api.nvim_buf_get_lines(view.buffer, 0, -1, false), "\n"):find("Turn ready", 1, true) ~= nil
  end))
  local has_mapping = false
  for _, mapping in ipairs(nvim.api.nvim_buf_get_keymap(view.buffer, "n")) do
    has_mapping = has_mapping or mapping.lhs == "R"
  end
  assert(has_mapping, "Attention view must offer the recorded-results action")
  nvim.api.nvim_feedkeys("R", "mx!", false)
  assert(nvim.wait(5000, function()
    return #requests == 1
  end))
  assert(displayed ~= nil)
  assert(table.concat(displayed, "\n"):find("Final answer.", 1, true))
  local request = requests[1]
  MiniTest.expect.equality(request.expected_generation, 4)
  MiniTest.expect.equality(request.keys, {
    {
      subject_kind = "session",
      subject_id = session_id,
      kind = "turn_ready",
      source_operation_id = ready.source_operation_id,
    },
  })

  view:dispose()
  view = assert(require("louiselm.ui.attention_view").open(socket_path, {
    agent_names = { "codex" },
    history_root = history_root,
    capability_path = capability_path,
  }))
  assert(nvim.wait(1000, function()
    return table.concat(nvim.api.nvim_buf_get_lines(view.buffer, 0, -1, false), "\n"):find("Turn ready", 1, true) ~= nil
  end))
  nvim.api.nvim_feedkeys("R", "mx!", false)
  view:dispose()
  nvim.wait(100)
  MiniTest.expect.equality(#requests, 1)
  MiniTest.expect.equality(fixture_error, nil)

  view = assert(require("louiselm.ui.attention_view").open(socket_path, {
    agent_names = { "codex" },
    history_root = history_root,
    capability_path = capability_path,
  }))
  assert(nvim.wait(1000, function()
    return view.snapshot ~= nil
  end))
  change_on_writer = true
  nvim.api.nvim_feedkeys("R", "mx!", false)
  assert(nvim.wait(5000, function()
    return changed
      and table
          .concat(nvim.api.nvim_buf_get_lines(view.buffer, 0, -1, false), "\n")
          :find("recorded result changed", 1, true)
        ~= nil
  end))
  MiniTest.expect.equality(#requests, 1)
  view:dispose()
  write(log_path, original_log)

  local api = assert(require("louiselm.session").new({
    codex = {
      provider = "test-service",
      command = nvim.v.progpath,
      args = {
        "--headless",
        "--noplugin",
        "-u",
        "tests/mock/init.lua",
        "-c",
        "lua require('louiselm.dev.mock_agent').run()",
      },
    },
  }, nil, { usage_directory = nvim.fs.joinpath(root, "usage") }))
  MiniTest.finally(function()
    assert(api:dispose())
  end)
  local live = assert(api:load_session("codex", session_id))
  assert(nvim.wait(6000, function()
    return live:inspect().status == "ready"
  end))
  view = assert(require("louiselm.ui.attention_view").open(socket_path, {
    agent_names = { "codex" },
    history_root = history_root,
    capability_path = capability_path,
  }))
  assert(nvim.wait(1000, function()
    return table.concat(nvim.api.nvim_buf_get_lines(view.buffer, 0, -1, false), "\n"):find("Turn ready", 1, true) ~= nil
  end))
  nvim.api.nvim_feedkeys("R", "mx!", false)
  assert(nvim.wait(1000, function()
    return table
      .concat(nvim.api.nvim_buf_get_lines(view.buffer, 0, -1, false), "\n")
      :find("No matching recorded results", 1, true) ~= nil
  end))
  MiniTest.expect.equality(#requests, 1)
end

local function dismissal_fixture(uncertain_count)
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(root, "p", 448) == 1)
  local capability_path = nvim.fs.joinpath(root, "operator-capability")
  write(capability_path, "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
  local function item(id, operation, stopped)
    return {
      subject_kind = "session",
      subject_id = id,
      kind = "turn_ready",
      source_operation_id = operation,
      created_at_ms = 1,
      stopped = stopped,
    }
  end
  local items = {
    item("stopped-one", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", true),
    item("stopped-two", "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", true),
    item("stopped-three", "cccccccc-cccc-4ccc-8ccc-cccccccccccc", true),
    item("unknown", "dddddddd-dddd-4ddd-8ddd-dddddddddddd", nil),
  }
  if uncertain_count then
    items = {}
    for index = 1, uncertain_count do
      items[index] = item("turn-" .. index, ("aaaaaaaa-aaaa-4aaa-8aaa-%012d"):format(index), true)
    end
  end
  local generation = 4
  local socket_path = nvim.fs.joinpath(root, "attention.sock")
  local listener = assert(nvim.uv.new_pipe(false))
  assert(listener:bind(socket_path))
  local streams, requests, fixture_error = {}, {}, nil
  assert(listener:listen(8, function(err)
    assert(not err)
    local stream = assert(nvim.uv.new_pipe(false))
    assert(listener:accept(stream))
    streams[#streams + 1] = stream
    local function snapshot()
      stream:write(nvim.json.encode({
        type = "snapshot",
        service = { component = "capture", version = "0.9.2", interfaces = { attention = 3 } },
        snapshot = { generation = generation, items = items },
      }) .. "\n")
    end
    snapshot()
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
          local request = nvim.json.decode(line)
          if request.type == "snapshot" then
            snapshot()
          elseif request.type == "clear_stopped" then
            requests[#requests + 1] = request
            if uncertain_count then
              items[uncertain_count].stopped = nil
              generation = generation + 1
              stream:write(nvim.json.encode({
                type = "mutation_error",
                request_id = request.request_id,
                message = "Attention changed",
              }) .. "\n")
              streams[1]:write(nvim.json.encode({ type = "attention_changed", generation = generation }) .. "\n")
              return
            end
            items = nvim.tbl_filter(function(current)
              for _, key in ipairs(request.keys) do
                if key.source_operation_id == current.source_operation_id then
                  return false
                end
              end
              return true
            end, items)
            generation = generation + 1
            stream:write(nvim.json.encode({
              type = "mutation_result",
              request_id = request.request_id,
              snapshot = { generation = generation, items = items },
            }) .. "\n")
          end
        end
      end)
    end)
  end))
  local view = assert(require("louiselm.ui.attention_view").open(socket_path, { capability_path = capability_path }))
  MiniTest.finally(function()
    view:dispose()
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
  assert(nvim.wait(1000, function()
    return view.snapshot ~= nil
  end))
  return view, requests, function()
    MiniTest.expect.equality(fixture_error, nil)
  end
end

T["dismisses one or all verified-stopped turns without selecting unknown items"] = function()
  local view, requests, check = dismissal_fixture()
  local mappings = {}
  for _, mapping in ipairs(nvim.api.nvim_buf_get_keymap(view.buffer, "n")) do
    mappings[mapping.lhs] = true
  end
  assert(mappings.d and mappings.D, "Attention must offer single and bulk dismissal")
  local function select(label)
    local lines = nvim.api.nvim_buf_get_lines(view.buffer, 0, -1, false)
    for index, line in ipairs(lines) do
      if line:find(label, 1, true) then
        nvim.api.nvim_win_set_cursor(0, { index, 0 })
        return
      end
    end
    error("missing card " .. label)
  end
  select("unknown")
  nvim.api.nvim_feedkeys("d", "mx!", false)
  nvim.wait(20)
  MiniTest.expect.equality(#requests, 0)
  select("stopped-one")
  nvim.api.nvim_feedkeys("d", "mx!", false)
  assert(nvim.wait(1000, function()
    return view.snapshot.generation == 5
  end))
  MiniTest.expect.equality(#requests[1].keys, 1)
  MiniTest.expect.equality(requests[1].keys[1].subject_id, "stopped-one")
  nvim.api.nvim_feedkeys("D", "mx!", false)
  assert(nvim.wait(1000, function()
    return view.snapshot.generation == 6
  end))
  MiniTest.expect.equality(#requests[2].keys, 2)
  MiniTest.expect.equality(#view.snapshot.items, 1)
  MiniTest.expect.equality(view.snapshot.items[1].subject_id, "unknown")
  check()
end

for _, count in ipairs({ 4, 51 }) do
  T["refreshes all " .. count .. " cards when one selected stop becomes unknown"] = function()
    local view, requests, check = dismissal_fixture(count)
    nvim.api.nvim_feedkeys("D", "mx!", false)
    assert(nvim.wait(1000, function()
      return view.snapshot.generation == 5 and not view.mutating
    end))
    MiniTest.expect.equality(#requests, 1)
    MiniTest.expect.equality(#requests[1].keys, count)
    MiniTest.expect.equality(#view.snapshot.items, count)
    MiniTest.expect.equality(view.snapshot.items[count].stopped, nil)
    check()
  end
end

return T
