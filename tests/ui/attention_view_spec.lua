local MiniTest = require("mini.test")
local Client = require("louiselm.capture.attention_client")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

local function text(buffer)
  return table.concat(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), "\n")
end

local function open_view(path)
  local view = assert(require("louiselm.ui.attention_view").open(path))
  MiniTest.finally(function()
    view:dispose()
  end)
  assert(nvim.wait(1000, function()
    return not text(view.buffer):find("Connecting", 1, true)
  end))
  return view
end

local function socket_peer()
  local path = nvim.fn.tempname()
  local listener = assert(nvim.uv.new_pipe(false))
  local streams = {}
  local peer = { path = path }
  MiniTest.finally(function()
    listener:close()
    for _, stream in ipairs(streams) do
      if not stream:is_closing() then
        stream:close()
      end
    end
    nvim.fn.delete(path)
  end)
  assert(listener:bind(path))
  assert(listener:listen(4, function(err)
    assert(not err, err)
    local stream = assert(nvim.uv.new_pipe(false))
    assert(listener:accept(stream))
    streams[#streams + 1] = stream
    peer.stream = stream
    stream:write(peer.frame .. "\n", function()
      if peer.disconnect then
        stream:close()
      end
    end)
  end))
  return peer
end

T["direct open and retry explain Capture 0.1.0, then show the upgraded inbox"] = function()
  local peer = socket_peer()
  -- Published capture-v0.1.0 initial snapshot, louiselm-620rk #10595.
  local frame = {
    type = "snapshot",
    service = { component = "capture", version = "0.1.0", interfaces = { attention = 1 } },
    snapshot = { generation = 0, items = {} },
  }
  peer.frame = nvim.json.encode(frame)
  for _ = 1, 2 do
    local view = open_view(peer.path)
    local message = text(view.buffer)
    assert(message:find("louiselm-capture 0.1.0", 1, true), message)
    assert(message:find("install a capture release supporting attention interface 3", 1, true), message)
    assert(message:find(":LouiselmAttention", 1, true), message)
    nvim.api.nvim_feedkeys("q", "mx!", false)
    assert(not nvim.api.nvim_buf_is_valid(view.buffer))
  end
  frame.service = { component = "capture", version = "0.2.0", interfaces = { attention = 3 } }
  peer.frame = nvim.json.encode(frame)
  assert(text(open_view(peer.path).buffer):find("No unresolved Attention items.", 1, true))
end

T["a disconnect in recorded results cannot bring back the stale inbox"] = function()
  local peer = socket_peer()
  peer.frame = nvim.json.encode({
    type = "snapshot",
    service = { component = "capture", version = "0.2.0", interfaces = { attention = 3 } },
    snapshot = {
      generation = 1,
      items = {
        { kind = "permission_required", subject_kind = "session", subject_id = "waiting", source_operation_id = "op" },
      },
    },
  })
  local view = open_view(peer.path)
  assert(text(view.buffer):find("Permission required", 1, true))
  nvim.api.nvim_feedkeys("R", "mx!", false)
  assert(text(view.buffer):find("Recorded results", 1, true))
  peer.stream:close()
  assert(nvim.wait(1000, function()
    return text(view.buffer):find("unavailable", 1, true) ~= nil
  end))
  local message = text(view.buffer)
  nvim.api.nvim_feedkeys("iR", "mx!", false)
  MiniTest.expect.equality(text(view.buffer), message)
  assert(message:find("Attention socket disconnected", 1, true), message)
  assert(message:find(":LouiselmAttention", 1, true))
end

T["missing service gives a recovery step without printing the socket path"] = function()
  local path = nvim.fn.tempname()
  local message = text(open_view(path).buffer)
  assert(message:find("could not connect to Attention socket", 1, true), message)
  assert(message:find("LOUISELM_ATTENTION_ENABLED", 1, true))
  assert(message:find("LOUISELM_CAPTURE_STATE_DIR", 1, true))
  assert(not message:find(path, 1, true))
end

T["wrong socket preserves the safe protocol error even when the peer hangs up"] = function()
  local peer = socket_peer()
  peer.frame, peer.disconnect = "private peer output", true
  local view = open_view(peer.path)
  local message = text(view.buffer)
  assert(message:find("Attention socket returned invalid JSON", 1, true), message)
  assert(message:find("LOUISELM_CAPTURE_STATE_DIR", 1, true))
  assert(not message:find(peer.frame, 1, true))
end

T["renders durable conditions read-only and ignores queued frames after close"] = function()
  local original = Client.connect
  local pipe = { closing = false, writes = {} }
  function pipe:connect(_, callback)
    callback()
  end
  function pipe:read_start(callback)
    self.read = callback
  end
  function pipe:read_stop() end
  function pipe:is_closing()
    return self.closing
  end
  function pipe:close()
    self.closing = true
  end
  function pipe:write(frame)
    self.writes[#self.writes + 1] = frame
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  Client.connect = function(path, callback, options)
    MiniTest.expect.equality(options.operator_capability, nil)
    options.pipe_factory = function()
      return pipe
    end
    return original(path, callback, options)
  end
  MiniTest.finally(function()
    Client.connect = original
  end)
  local view = assert(require("louiselm.ui.attention_view").open("/tmp/attention.sock"))
  MiniTest.finally(function()
    view:dispose()
  end)
  local item = {
    subject_kind = "session",
    subject_id = "test-session",
    kind = "session_failed",
    source_operation_id = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
    reason = "untrusted text must never render",
  }
  local function send(items)
    pipe.read(nil, nvim.json.encode({
      type = "snapshot",
      service = { component = "capture", version = "0.9.2", interfaces = { attention = 3 } },
      snapshot = { generation = 1, items = items },
    }) .. "\n")
  end
  local async = assert(nvim.uv.new_async(function()
    assert(nvim.in_fast_event())
    send({ item })
  end))
  MiniTest.finally(function()
    async:close()
  end)
  async:send()
  assert(nvim.wait(1000, function()
    return table.concat(nvim.api.nvim_buf_get_lines(view.buffer, 0, -1, false), "\n"):find("Session failed", 1, true)
      ~= nil
  end))
  local lines = table.concat(nvim.api.nvim_buf_get_lines(view.buffer, 0, -1, false), "\n")
  assert(lines:find(item.subject_id, 1, true))
  assert(not lines:find(item.reason, 1, true))
  MiniTest.expect.equality(nvim.bo[view.buffer].modifiable, false)
  MiniTest.expect.equality(pipe.writes, {})
  send({})
  assert(nvim.wait(1000, function()
    return table.concat(nvim.api.nvim_buf_get_lines(view.buffer, 0, -1, false), "\n"):find("No unresolved", 1, true)
      ~= nil
  end))
  item.kind = "unrecognized"
  send({ item })
  assert(nvim.wait(1000, function()
    return nvim.api.nvim_buf_get_lines(view.buffer, 0, -1, false)[1] == "Attention unavailable: invalid durable item"
  end))
  send({ item })
  pipe.read(nil, nil)
  view:dispose()
  nvim.wait(20)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(view.buffer), false)
  MiniTest.expect.equality(pipe.closing, true)
end

T["command requires opt-in and repeated registration disposes its view"] = function()
  local Command = require("louiselm.ui.chat.command")
  local View = require("louiselm.ui.attention_view")
  local original = View.open
  local opened, disposed = 0, 0
  ---@diagnostic disable-next-line: duplicate-set-field
  View.open = function()
    opened = opened + 1
    return {
      buffer = 0,
      disposed = false,
      dispose = function()
        disposed = disposed + 1
        return true
      end,
    }
  end
  MiniTest.finally(function()
    Command.configure(nil)
    Command.register()
    View.open = original
  end)
  Command.configure(nil)
  Command.register()
  local ok, err = pcall(nvim.cmd, "LouiselmAttention")
  MiniTest.expect.equality(ok, false)
  assert(tostring(err):find("Attention is disabled", 1, true))
  MiniTest.expect.equality(opened, 0)
  Command.configure({ attention = { enabled = true } })
  nvim.cmd("LouiselmAttention")
  MiniTest.expect.equality(opened, 1)
  Command.register()
  MiniTest.expect.equality(disposed, 1)
end

return T
