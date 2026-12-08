local MiniTest = require("mini.test")
local AttentionClient = require("louiselm.workflow.attention_client")

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim
local T = MiniTest.new_set()

local function fake_pipe()
  local pipe = { closing = false, writes = {} }
  function pipe:connect(_, callback)
    self.connect_callback = callback
  end
  function pipe:read_start(callback)
    self.read_callback = callback
  end
  function pipe:read_stop() end
  function pipe:write(value)
    self.writes[#self.writes + 1] = value
  end
  function pipe:is_closing()
    return self.closing
  end
  function pipe:close()
    self.closing = true
  end
  return pipe
end

local function snapshot(generation)
  return { generation = generation, items = {} }
end

T["schedules snapshots and rereads after generation invalidation"] = function()
  local pipe = fake_pipe()
  local snapshots = {}
  local client = assert(AttentionClient.connect("/tmp/attention.sock", function(value)
    MiniTest.expect.equality(nvim.in_fast_event(), false)
    snapshots[#snapshots + 1] = value
  end, {
    operator_capability = "operator-secret",
    pipe_factory = function()
      return pipe
    end,
  }))
  pipe.connect_callback()

  local async
  async = nvim.uv.new_async(function()
    MiniTest.expect.equality(nvim.in_fast_event(), true)
    local frame = nvim.json.encode({
      type = "snapshot",
      service = { component = "capture", version = "0.9.2", interfaces = { attention = 3 } },
      snapshot = snapshot(1),
    }) .. "\n"
    pipe.read_callback(nil, frame:sub(1, 10))
    pipe.read_callback(nil, frame:sub(11) .. nvim.json.encode({ type = "attention_changed", generation = 2 }) .. "\n")
    async:close()
  end)
  async:send()
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      return #pipe.writes == 1
    end),
    true
  )
  MiniTest.expect.equality(#snapshots, 1)
  MiniTest.expect.equality(pipe.writes, { '{"type":"snapshot"}\n' })
  assert(client:dispose())
end

T["fails pending requests once and ignores frames queued before disposal"] = function()
  local pipe = fake_pipe()
  local snapshots, completions = {}, {}
  local client = assert(AttentionClient.connect("/tmp/attention.sock", function(value)
    snapshots[#snapshots + 1] = value
  end, {
    operator_capability = "operator-secret",
    pipe_factory = function()
      return pipe
    end,
  }))
  pipe.connect_callback()
  pipe.read_callback(nil, nvim.json.encode({
    type = "snapshot",
    service = { component = "capture", version = "0.9.2", interfaces = { attention = 3 } },
    snapshot = snapshot(0),
  }) .. "\n")
  assert(nvim.wait(1000, function()
    return #snapshots == 1
  end))
  assert(client:clear_session("session", function(value, error_message)
    completions[#completions + 1] = { value = value, error_message = error_message }
  end))
  pipe.read_callback(
    nil,
    nvim.json.encode({ type = "mutation_result", request_id = "1", snapshot = snapshot(1) }) .. "\n"
  )
  assert(client:dispose())
  assert(client:dispose())
  pipe.read_callback(nil, nil)
  nvim.wait(20)
  MiniTest.expect.equality(snapshots, { snapshot(0) })
  MiniTest.expect.equality(completions, { { error_message = "Attention socket client is disposed" } })
  MiniTest.expect.equality(pipe.closing, true)
end

T["correlates mutation results and ignores late callbacks after disposal"] = function()
  local pipe = fake_pipe()
  local result
  local client = assert(AttentionClient.connect("/tmp/attention.sock", function() end, {
    operator_capability = "operator-secret",
    pipe_factory = function()
      return pipe
    end,
  }))
  pipe.connect_callback()
  pipe.read_callback(nil, nvim.json.encode({
    type = "snapshot",
    service = { component = "capture", version = "0.9.2", interfaces = { attention = 3 } },
    snapshot = snapshot(0),
  }) .. "\n")
  nvim.wait(20)
  assert(client:upsert({ kind = "turn_ready" }, function(value, error_message)
    result = { value, error_message }
  end))
  local request = nvim.json.decode(pipe.writes[1])
  MiniTest.expect.equality(request.type, "upsert")
  MiniTest.expect.equality(request.request_id, "1")
  MiniTest.expect.equality(request.capability, "operator-secret")
  pipe.read_callback(nil, nvim.json.encode({
    type = "mutation_result",
    request_id = "1",
    snapshot = snapshot(1),
  }) .. "\n")
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      return result ~= nil
    end),
    true
  )
  MiniTest.expect.equality(result[1].generation, 1)
  assert(client:dispose())
  pipe.read_callback(nil, nvim.json.encode({
    type = "snapshot",
    service = { component = "capture", version = "0.9.2", interfaces = { attention = 3 } },
    snapshot = snapshot(2),
  }) .. "\n")
  nvim.wait(20)
end

T["clears all conditions or one kind for a Session"] = function()
  local pipe = fake_pipe()
  local client = assert(AttentionClient.connect("/tmp/attention.sock", function() end, {
    operator_capability = "operator-secret",
    pipe_factory = function()
      return pipe
    end,
  }))
  pipe.connect_callback()
  pipe.read_callback(nil, nvim.json.encode({
    type = "snapshot",
    service = { component = "capture", version = "0.9.2", interfaces = { attention = 3 } },
    snapshot = snapshot(0),
  }) .. "\n")
  nvim.wait(20)
  assert(client:clear_session("codex/session-1", function() end))
  local request = nvim.json.decode(pipe.writes[1])
  MiniTest.expect.equality(request, {
    type = "clear_session",
    request_id = "1",
    session_id = "codex/session-1",
    capability = "operator-secret",
  })
  assert(client:clear_session_kind("codex/session-1", "turn_ready", function() end))
  request = nvim.json.decode(pipe.writes[2])
  MiniTest.expect.equality(request, {
    type = "clear_session_kind",
    request_id = "2",
    session_id = "codex/session-1",
    kind = "turn_ready",
    capability = "operator-secret",
  })
  assert(client:dispose())
end

T["reported seen results retain the observed generation and surface a stale refusal"] = function()
  local pipe = fake_pipe()
  local client = assert(AttentionClient.connect("/tmp/attention.sock", function() end, {
    operator_capability = "operator-secret",
    pipe_factory = function()
      return pipe
    end,
  }))
  MiniTest.finally(function()
    client:dispose()
  end)
  pipe.connect_callback()
  pipe.read_callback(nil, nvim.json.encode({
    type = "snapshot",
    service = { component = "capture", version = "0.9.2", interfaces = { attention = 3 } },
    snapshot = snapshot(4),
  }) .. "\n")
  assert(nvim.wait(1000, function()
    return client.ready
  end))
  local key = {
    subject_kind = "session",
    subject_id = "session-1",
    kind = "turn_ready",
    source_operation_id = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
  }
  local result, failure
  assert(client:clear_seen(4, { key }, function(value, err)
    result, failure = value, err
  end))
  local request = nvim.json.decode(pipe.writes[1])
  MiniTest.expect.equality(request.expected_generation, 4)
  MiniTest.expect.equality(request.keys, { key })
  pipe.read_callback(nil, nvim.json.encode({
    type = "mutation_error",
    request_id = request.request_id,
    message = "Attention changed; refresh the displayed results",
  }) .. "\n")
  assert(nvim.wait(1000, function()
    return failure ~= nil
  end))
  MiniTest.expect.equality(result, nil)
  MiniTest.expect.equality(failure, "Attention changed; refresh the displayed results")
end

T["read-only observer needs no capability and cannot mutate"] = function()
  local pipe = fake_pipe()
  local snapshots = {}
  local client = assert(AttentionClient.connect("/tmp/attention.sock", function(value)
    snapshots[#snapshots + 1] = value
  end, {
    pipe_factory = function()
      return pipe
    end,
  }))
  MiniTest.finally(function()
    client:dispose()
  end)
  pipe.connect_callback()
  pipe.read_callback(nil, nvim.json.encode({
    type = "snapshot",
    service = { component = "capture", version = "0.9.2", interfaces = { attention = 3 } },
    snapshot = snapshot(1),
  }) .. "\n")
  assert(nvim.wait(1000, function()
    return #snapshots == 1
  end))
  local sent, err = client:clear_session("session", function()
    error("read-only mutation")
  end)
  MiniTest.expect.equality({ sent, err }, { false, "Attention client is read-only" })
  MiniTest.expect.equality(pipe.writes, {})
end

return T
