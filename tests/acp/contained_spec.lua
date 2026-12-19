local MiniTest = require("mini.test")
local Transport = require("louiselm.acp.transport")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

T["launcher diagnostics retain only matching closed payload-free categories"] = function()
  local Launch = require("louiselm.acp.launch")
  local selected = { run_id = "run-1", session_id = "worker-1" }
  local record = {
    schema = "louiselm.launch-failure/2",
    run_id = selected.run_id,
    session_id = selected.session_id,
    phase = "bootstrap_handoff",
    code = "timeout",
    next_step = "recovery_required",
  }
  local function message(value)
    return "agent process exited: LOUISELM_LAUNCH_FAILURE " .. nvim.json.encode(value) .. "\nprivate process prose"
  end
  MiniTest.expect.equality(Launch.decode_failure(message(record), selected), {
    phase = "bootstrap_handoff",
    code = "timeout",
    next_step = "recovery_required",
  })
  for _, phase in ipairs({
    "identity_acquire",
    "broker_transport",
    "capability_create",
    "launch_resolve",
    "receipt_store",
    "receipt_sign",
  }) do
    local failure = nvim.tbl_extend("force", record, { phase = phase, code = "unavailable" })
    MiniTest.expect.equality(Launch.decode_failure(message(failure), selected), {
      phase = phase,
      code = "unavailable",
      next_step = "recovery_required",
    })
  end
  local mismatch = nvim.tbl_extend("force", record, { phase = "host_uid_map", code = "refused" })
  MiniTest.expect.equality(Launch.decode_failure(message(mismatch), selected), {
    phase = "host_uid_map",
    code = "refused",
    next_step = "recovery_required",
  })
  for _, changed in ipairs({
    { phase = "host_private" },
    { phase = "host_uid_map", code = "spawn_failed" },
    { run_id = "other-run" },
    { session_id = "other-session" },
    { phase = "private process prose" },
    { code = "private process prose" },
    { next_step = "private process prose" },
    { phase = "launcher", code = "cleanup_unproven", next_step = "inspect" },
    { phase = "workspace_prepare", code = "cleanup_unproven", next_step = "recovery_required" },
    { payload = "private process prose" },
    { schema = "unknown" },
  }) do
    MiniTest.expect.equality(Launch.decode_failure(message(nvim.tbl_extend("force", record, changed)), selected), nil)
  end
  MiniTest.expect.equality(Launch.decode_failure(message(record) .. "\n" .. message(record), selected), nil)
  local missing = nvim.deepcopy(record)
  missing.next_step = nil
  MiniTest.expect.equality(Launch.decode_failure(message(missing), selected), nil)
  MiniTest.expect.equality(Launch.decode_failure("LOUISELM_LAUNCH_FAILURE invalid JSON", selected), nil)
  MiniTest.expect.equality(Launch.decode_failure(string.rep("x", 32769), selected), nil)
end

local function request()
  return {
    schema = "louiselm.launch.request/3",
    protocol_version = 1,
    request_id = "launch-1",
    authorization_id = "authorization-1",
    session_id = "worker-1",
    run_id = "run-1",
    agent_id = "codex",
    envelope_id = "envelope-1",
    envelope_revision = 1,
    skills = {
      mode = "enabled",
      generation_digest = "sha256:" .. string.rep("a", 64),
      view_digest = "sha256:" .. string.rep("c", 64),
    },
    session_input_manifest_id = "sha256:" .. string.rep("b", 64),
  }
end

T["launch document matches the Rust canonical field order"] = function()
  local Launch = require("louiselm.acp.launch")
  local bytes = assert(Launch.encode(request()))
  MiniTest.expect.equality(
    bytes,
    '{"schema":"louiselm.launch.request/3","protocol_version":1,"request_id":"launch-1","authorization_id":"authorization-1","session_id":"worker-1","run_id":"run-1","agent_id":"codex","envelope_id":"envelope-1","envelope_revision":1,"skills":{"mode":"enabled","generation_digest":"sha256:'
      .. string.rep("a", 64)
      .. '","view_digest":"sha256:'
      .. string.rep("c", 64)
      .. '"},"session_input_manifest_id":"sha256:'
      .. string.rep("b", 64)
      .. '"}'
  )
  local malformed = request()
  malformed.command = "injected"
  local value, err = Launch.encode(malformed)
  MiniTest.expect.equality(value, nil)
  MiniTest.expect.equality(err, "unknown launch request field: command")
  for _, field in ipairs({ "session_id", "run_id", "envelope_revision", "skills" }) do
    malformed = request()
    malformed[field] = "../invalid"
    value, err = Launch.encode(malformed)
    MiniTest.expect.equality(value, nil)
    MiniTest.expect.equality(err, "invalid launch request field: " .. field)
  end
end

T["skills off is explicit and cannot carry Generation authority"] = function()
  local Launch = require("louiselm.acp.launch")
  local selected = request()
  selected.skills = { mode = "off", view_digest = "sha256:" .. string.rep("c", 64) }
  local bytes = assert(Launch.encode(selected))
  MiniTest.expect.equality(nvim.json.decode(bytes).skills.mode, "off")
  MiniTest.expect.equality(nvim.json.decode(bytes).skills.generation_digest, nil)
  for _, skills in ipairs({
    { view_digest = selected.skills.view_digest },
    { mode = "off", view_digest = selected.skills.view_digest, generation_digest = "sha256:" .. string.rep("a", 64) },
    { mode = "enabled", view_digest = selected.skills.view_digest },
    { mode = "unknown", view_digest = selected.skills.view_digest },
  }) do
    selected.skills = skills
    local value, err = Launch.encode(selected)
    MiniTest.expect.equality(value, nil)
    MiniTest.expect.equality(err, "invalid launch request field: skills")
  end
end

T["contained transport sends the launch first and leaves cleanup to its supervisor"] = function()
  local writes, kills = {}, {}
  local command, options
  local transport = assert(Transport.start({ provider = "openai", command = "must-not-run", args = {} }, {
    cwd = "/workspace",
    env = { LOUISELM_AGENT_NAME = "configured" },
    launch_request = request(),
  }, function(argv, opts)
    command, options = argv, opts
    return {
      write = function(_, data)
        writes[#writes + 1] = data or "EOF"
      end,
      kill = function(_, signal)
        kills[#kills + 1] = signal
      end,
      is_closing = function()
        return false
      end,
    }
  end))
  MiniTest.expect.equality(
    command,
    { "/usr/bin/sudo", "-n", "/usr/local/lib/louiselm/current/bin/louiselm-launch", "run" }
  )
  MiniTest.expect.equality(options.cwd, "/")
  MiniTest.expect.equality(options.clear_env, true)
  MiniTest.expect.equality(options.env, { PATH = "/usr/bin:/bin" })
  MiniTest.expect.equality(nvim.json.decode(writes[1]).session_id, "worker-1")
  assert(transport:send({ jsonrpc = "2.0", id = 1, method = "initialize" }))
  MiniTest.expect.equality(nvim.json.decode(writes[2]).method, "initialize")
  transport.options.launch_request = nil -- Caller mutation cannot change cleanup ownership.
  assert(transport:close())
  assert(transport:close())
  MiniTest.expect.equality(writes[3], "EOF")
  MiniTest.expect.equality(#writes, 3)
  MiniTest.expect.equality(kills, {})
end

T["invalid launch never starts a process; failed prefix closes its input"] = function()
  local starts, closes = 0, 0
  local function system()
    starts = starts + 1
    return {
      write = function(_, data)
        if data then
          error("broken pipe")
        end
        closes = closes + 1
      end,
      kill = function()
        error("must not kill supervisor")
      end,
    }
  end
  local malformed = request()
  malformed.extra = true
  local transport, err = Transport.start(
    { provider = "openai", command = "unused", args = {} },
    { launch_request = malformed },
    system
  )
  MiniTest.expect.equality(transport, nil)
  MiniTest.expect.equality(err, "unknown launch request field: extra")
  MiniTest.expect.equality(starts, 0)
  transport, err = Transport.start(
    { provider = "openai", command = "unused", args = {} },
    { launch_request = request() },
    system
  )
  MiniTest.expect.equality(transport, nil)
  MiniTest.expect.equality(err, "could not write launch request")
  MiniTest.expect.equality(closes, 1)
end

T["only this supervisor's complete successful Disposal attestation proves exit"] = function()
  local launch = request()
  local function line(value)
    local bytes = assert(require("louiselm.acp.launch").encode(value))
    return "LOUISELM_DISPOSAL/1 " .. nvim.fn.sha256(bytes) .. " " .. string.rep("a", 64) .. "\n"
  end
  local proof = line(launch)
  local function verify(message, code, signal, stream_error)
    local stderr, finish
    local transport = assert(
      Transport.start(
        { provider = "openai", command = "unused", args = {} },
        { launch_request = launch },
        function(_, opts, callback)
          stderr, finish = opts.stderr, callback
          return { write = function() end }
        end
      )
    )
    assert(transport:close())
    stderr(nil, message:sub(1, 23))
    stderr(nil, message:sub(24))
    stderr(stream_error, nil)
    MiniTest.expect.equality(transport.disposed_session, nil)
    finish({ code = code or 0, signal = signal or 0 })
    return transport.disposed_session == launch.session_id
  end
  for _, invalid in ipairs({ "", proof:sub(1, -2), proof .. proof, "extra" .. proof, proof:sub(1, -3) .. "G\n" }) do
    MiniTest.expect.equality(verify(invalid), false)
  end
  for _, field in ipairs({ "run_id", "session_id", "authorization_id", "request_id" }) do
    local stale = nvim.deepcopy(launch)
    stale[field] = "previous"
    MiniTest.expect.equality(verify(line(stale)), false)
  end
  MiniTest.expect.equality(verify(proof, 1), false)
  MiniTest.expect.equality(verify(proof, 0, 15), false)
  MiniTest.expect.equality(verify(proof, 0, 0, "EIO"), false)
  MiniTest.expect.equality(verify(proof), true)
end

return T
