local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Gate = require("louiselm.phone_control.admission_gate")
local Clock = require("louiselm.phone_control.boot_clock")
local Process = require("louiselm.phone_control.process_identity")
local Action = require("louiselm.phone_control.action")

local T = MiniTest.new_set()

local function pair(path)
  local listener = assert(nvim.uv.new_pipe(false))
  local client = assert(nvim.uv.new_pipe(false))
  local peer
  assert(listener:bind(path) == 0)
  assert(listener:listen(1, function(err)
    assert(not err)
    peer = assert(nvim.uv.new_pipe(false))
    assert(listener:accept(peer) == 0)
  end) == 0)
  client:connect(path, function(err)
    assert(not err)
  end)
  assert(nvim.wait(5000, function()
    return peer ~= nil
  end))
  return listener, client, peer
end

local function opened(object)
  local result
  object:open(function(ok)
    result = ok
  end)
  assert(nvim.wait(5000, function()
    return result ~= nil
  end))
  assert(result)
end

local function fixture(receiver_pid, guard_pid)
  local directory = nvim.fn.tempname()
  assert(nvim.fn.mkdir(directory, "p") == 1)
  local gate_listener, gate, gate_peer = pair(directory .. "/gate")
  local controller_listener, controller, controller_peer = pair(directory .. "/controller")
  local namespace = assert(nvim.uv.fs_readlink("/proc/self/ns/pid"))
  local service = { "python3", nvim.fn.getcwd() .. "/tests/fixtures/phone_clock_verifier.py", "healthy" }
  local guard_process = assert(Process.new(guard_pid or nvim.uv.os_getpid(), namespace, service))
  local receiver_process = assert(Process.new(receiver_pid or nvim.uv.os_getpid(), namespace, service))
  local clock = Clock.new(service)
  MiniTest.finally(function()
    guard_process:dispose()
    receiver_process:dispose()
    clock:dispose()
    for _, pipe in ipairs({ gate_listener, gate, gate_peer, controller_listener, controller, controller_peer }) do
      if not pipe:is_closing() then
        pipe:close()
      end
    end
    nvim.fn.delete(directory, "rf")
  end)
  opened(guard_process)
  opened(receiver_process)
  opened(clock)
  local start = assert(clock:sample())
  local options = {
    gate = gate,
    controller = controller,
    guard_process = guard_process,
    receiver_process = receiver_process,
    clock = clock,
    started = start,
    remaining_ms = 5000,
    session = {},
    projection = { revision = 1 },
    expected_revision = 1,
    payload_hash = nvim.fn.sha256(string.char(1) .. "phone"),
    controller_id = string.rep("01", 16),
    operation_id = string.rep("02", 16),
    gate_id = string.rep("03", 16),
  }
  return options, gate_peer, controller_peer
end

T["a one-use check writes exact operation witnesses without yielding"] = function()
  local options, gate_peer, controller_peer = fixture()
  local messages = {}
  for index, peer in ipairs({ gate_peer, controller_peer }) do
    peer:read_start(function(err, data)
      assert(not err)
      if data ~= nil then
        messages[index] = (messages[index] or "") .. data
      end
    end)
  end
  local gate = assert(Gate.new(options))
  local scheduled = false
  nvim.schedule(function()
    scheduled = true
  end)
  options.started.namespace = "invalid"
  MiniTest.expect.equality(Gate.check(gate, options.session, "phone"), true)
  MiniTest.expect.equality(scheduled, false)
  MiniTest.expect.equality(Gate.check(gate, options.session, "phone"), false)
  assert(nvim.wait(5000, function()
    return messages[1] ~= nil
      and messages[1]:find("\n", 1, true) ~= nil
      and messages[2] ~= nil
      and messages[2]:find("\n", 1, true) ~= nil
  end))
  for index, kind in ipairs({ "gate_use", "action_witness" }) do
    MiniTest.expect.equality(nvim.json.decode(messages[index]), {
      v = 2,
      type = kind,
      controller_id = options.controller_id,
      operation_id = options.operation_id,
      gate_id = options.gate_id,
    })
  end
end

T["the registered receiver socket is a one-use, operation-bound gate"] = function()
  local options, _, peer = fixture()
  local received = ""
  peer:read_start(function(err, data)
    assert(not err)
    if data then
      received = received .. data
    end
  end)
  local gate = assert(Gate.registered(options))
  local scheduled = false
  nvim.schedule(function()
    scheduled = true
  end)
  MiniTest.expect.equality(Gate.check(gate, options.session, "phone"), true)
  MiniTest.expect.equality(scheduled, false)
  MiniTest.expect.equality(Gate.check(gate, options.session, "phone"), false)
  assert(nvim.wait(5000, function()
    return received:find("\n", 1, true) ~= nil
  end))
  MiniTest.expect.equality(nvim.json.decode(received), {
    v = 2,
    type = "gate_use",
    controller_id = options.controller_id,
    operation_id = options.operation_id,
    gate_id = options.gate_id,
  })
end

T["a queue gate binds the reviewed queue revision and exact mutation"] = function()
  local options = fixture()
  local entry = string.rep("ab", 16)
  local queue = { action = 6, id = entry, position = 2 }
  options.queue = queue
  options.expected_revision = 4
  options.projection.revision = 9
  options.payload_hash = nvim.fn.sha256(string.char(1) .. string.rep(string.char(0xab), 16) .. string.char(0, 2))
  local gate = assert(Gate.registered(options))
  MiniTest.expect.equality(Gate.check_queue(gate, options.session, queue, 4), true)
  MiniTest.expect.equality(Gate.check_queue(gate, options.session, queue, 4), false)
  for _, changed in ipairs({
    { action = 6, id = entry, position = 1 },
    { action = 6, id = string.rep("cd", 16), position = 2 },
    { action = 5, id = entry },
  }) do
    gate = assert(Gate.registered(options))
    MiniTest.expect.equality(Gate.check_queue(gate, options.session, changed, 4), false)
  end
  gate = assert(Gate.registered(options))
  MiniTest.expect.equality(Gate.check_queue(gate, options.session, queue, 5), false)
  options.queue.position = 1
  MiniTest.expect.equality(Gate.registered(options), nil)
end

T["an Answer gate binds the current question, offered index and signed bytes"] = function()
  local options = fixture()
  local payload = string.char(1, 0, 0, 0, 0, 0, 0, 0, 12, 2)
  options.payload_hash = nvim.fn.sha256(payload)
  options.answer = { subject = "history-subject", sequence = 12, option_index = 2, payload = payload }
  local gate = assert(Gate.registered(options))
  options.answer.option_index = 1
  MiniTest.expect.equality(Gate.check_answer(gate, options.session, "history-subject", 1, 12, 2), true)
  MiniTest.expect.equality(Gate.check_answer(gate, options.session, "history-subject", 1, 12, 2), false)

  ---@type {subject:string, revision:integer, sequence:integer, option_index:integer}[]
  local changes = {
    { subject = "other", revision = 1, sequence = 12, option_index = 2 },
    { subject = "history-subject", revision = 2, sequence = 12, option_index = 2 },
    { subject = "history-subject", revision = 1, sequence = 13, option_index = 2 },
    { subject = "history-subject", revision = 1, sequence = 12, option_index = 1 },
  }
  for _, changed in ipairs(changes) do
    options.answer.option_index = 2
    local other = assert(Gate.registered(options))
    MiniTest.expect.equality(
      Gate.check_answer(
        other,
        options.session,
        changed.subject,
        changed.revision,
        changed.sequence,
        changed.option_index
      ),
      false
    )
    MiniTest.expect.equality(Gate.check_answer(other, options.session, "history-subject", 1, 12, 2), false)
  end
  options.answer.sequence = 13
  MiniTest.expect.equality(Gate.registered(options), nil)
  options.answer.sequence = 12
  options.answer.option_index = 1
  MiniTest.expect.equality(Gate.registered(options), nil)
  options.answer.option_index = 2
  options.payload_hash = string.rep("00", 32)
  MiniTest.expect.equality(Gate.registered(options), nil)
end

T["a Stop gate binds the exact Session turn and revision"] = function()
  local options = fixture()
  local target = string.rep("ab", 16)
  options.payload_hash = nvim.fn.sha256(string.char(1) .. string.rep(string.char(0xab), 16))
  options.stop_turn_id = target
  local gate = assert(Gate.registered(options))
  MiniTest.expect.equality(Gate.check_stop(gate, options.session, target), true)
  MiniTest.expect.equality(Gate.check_stop(gate, options.session, target), false)
  for _, change in ipairs({ "target", "session", "revision" }) do
    options.projection.revision = 1
    gate = assert(Gate.registered(options))
    if change == "revision" then
      options.projection.revision = 2
    end
    MiniTest.expect.equality(
      Gate.check_stop(
        gate,
        change == "session" and {} or options.session,
        change == "target" and string.rep("cd", 16) or target
      ),
      false
    )
  end
  options.stop_turn_id = string.rep("cd", 16)
  MiniTest.expect.equality(Gate.registered(options), nil)
end

T["a settings gate binds the advertised value and stays cuttable until the write"] = function()
  local options, _, peer = fixture()
  local payload = string.char(1, 1, 2)
  options.payload_hash = nvim.fn.sha256(payload)
  options.setting = { option_index = 1, choice_index = 2 }
  options.session.state = {
    status = "ready",
    config_options = {
      {
        id = "model",
        name = "Model",
        category = "model",
        type = "select",
        current_value = "a",
        options = { { value = "a", name = "A" }, { value = "b", name = "B" } },
      },
    },
  }
  local gate = assert(Gate.registered(options))
  MiniTest.expect.equality(Gate.prepare_setting(gate, options.session, "model", "b"), true)
  options.session.state.status, options.projection.revision = "configuring", 2
  MiniTest.expect.equality(Gate.check_setting(gate, options.session, "model", "b"), true)
  MiniTest.expect.equality(Gate.check_setting(gate, options.session, "model", "b"), false)

  options.session.state.status, options.projection.revision = "ready", 1
  gate = assert(Gate.registered(options))
  MiniTest.expect.equality(Gate.prepare_setting(gate, options.session, "model", "a"), false)
  gate = assert(Gate.registered(options))
  MiniTest.expect.equality(Gate.prepare_setting(gate, options.session, "model", "b"), true)
  options.session.state.status, options.projection.revision = "configuring", 2
  options.session.state.config_options[1].options[2].value = "different"
  MiniTest.expect.equality(Gate.check_setting(gate, options.session, "model", "b"), false)
  options.session.state.config_options[1].options[2].value = "b"

  options.session.state.status, options.projection.revision = "ready", 1
  gate = assert(Gate.registered(options))
  MiniTest.expect.equality(Gate.prepare_setting(gate, options.session, "model", "b"), true)
  options.session.state.status, options.projection.revision = "configuring", 2
  peer:close()
  nvim.wait(25)
  MiniTest.expect.equality(Gate.check_setting(gate, options.session, "model", "b"), false)
  options.setting.choice_index = 1
  MiniTest.expect.equality(Gate.registered(options), nil)
end

T["a replacement gate is one-use and cuttable after preparation"] = function()
  local options, _, controller_peer = fixture()
  local target, entry, operation = string.rep("ab", 16), string.rep("cd", 16), string.rep("ef", 16)
  local function bytes(value)
    return (value:gsub("..", function(pair)
      return string.char(tonumber(pair, 16))
    end))
  end
  options.replacement = { target = target, entry = entry, operation = operation }
  options.payload_hash = nvim.fn.sha256(string.char(1) .. bytes(target) .. bytes(entry) .. bytes(operation))
  local gate = assert(Gate.registered(options))
  MiniTest.expect.equality(Gate.prepare_replacement(gate, options.session, target, entry, operation), true)
  controller_peer:close()
  nvim.wait(25)
  MiniTest.expect.equality(Gate.check_replacement(gate, options.session, target, entry, operation), false)
  MiniTest.expect.equality(Gate.check_replacement(gate, options.session, target, entry, operation), false)
end

T["a queued phone gate binds the entry and grant and is cuttable before dispatch"] = function()
  local options, _, peer = fixture()
  options.origin = { grant_id = string.rep("ab", 16), grant_revision = 2, receiver_identity = string.rep("cd", 32) }
  local entry = { id = options.operation_id, phone_origin = nvim.deepcopy(options.origin) }
  local gate = assert(Gate.registered_queued(options))
  MiniTest.expect.equality(Gate.check_queued(gate, options.session, entry), true)
  MiniTest.expect.equality(Gate.check_queued(gate, options.session, entry), false)
  gate = assert(Gate.registered_queued(options))
  local wrong = nvim.deepcopy(entry)
  wrong.phone_origin.grant_revision = 3
  MiniTest.expect.equality(Gate.check_queued(gate, options.session, wrong), false)
  gate = assert(Gate.registered_queued(options))
  peer:close()
  nvim.wait(25)
  MiniTest.expect.equality(Gate.check_queued(gate, options.session, entry), false)
end

T["a phone Stop is journaled before the guarded exact Session action"] = function()
  local options = fixture()
  local target = string.rep("ab", 16)
  options.payload_hash = nvim.fn.sha256(string.char(1) .. string.rep(string.char(0xab), 16))
  options.stop_turn_id = target
  local session, calls, stops, observer, terminal = options.session, {}, 0, nil, nil
  session.owner = { sessions = { s = session } }
  function session:inspect()
    return { id = "s", status = "running", turn_id = target }
  end
  function session:stop(turn_id)
    stops = stops + 1
    MiniTest.expect.equality(turn_id, target)
    MiniTest.expect.equality(calls[1], "begin")
    return true
  end
  function session:on(callback)
    observer = callback
    return function() end
  end
  function options.projection:page()
    return {}
  end
  local journal = {}
  function journal:run(message, callback)
    calls[#calls + 1] = message.type
    nvim.schedule(function()
      callback({ type = message.type == "begin" and "begun" or "recorded" })
    end)
  end
  local action = Action.new({
    journal = journal,
    generation = string.rep("09", 16),
    session = session,
    projection = options.projection,
    current = function()
      return true
    end,
    on_terminal = function(outcome)
      terminal = outcome
    end,
    authorize = function(done)
      done({ gate = assert(Gate.registered(options)), release = function() end })
    end,
  })
  MiniTest.finally(function()
    action:dispose()
  end)
  local result
  action:stop(
    { action = 9, operation_id = options.operation_id, expected_revision = 1, payload_hash = options.payload_hash },
    target,
    function(value)
      result = value
    end
  )
  assert(nvim.wait(5000, function()
    return result ~= nil
  end))
  MiniTest.expect.equality({ stops, result.state, calls }, { 1, "accepted", { "begin", "report" } })
  assert(observer)({ type = "queue_changed", data = { stop = { target_turn_id = target, status = "acknowledged" } } })
  assert(nvim.wait(5000, function()
    return terminal ~= nil
  end))
  MiniTest.expect.equality({ terminal, calls }, { "completed", { "begin", "report", "report" } })
end

T["a setting remains pending until its acknowledgement and option record are durable"] = function()
  for _, scenario in ipairs({ "unconfirmed", "confirmed", "storage_failure" }) do
    local options = fixture()
    options.payload_hash = nvim.fn.sha256(string.char(1, 1, 2))
    options.setting = { option_index = 1, choice_index = 2 }
    local session, pending, terminal, reports, flush = options.session, nil, nil, {}, nil
    session.state = {
      id = "s",
      status = "ready",
      config_options = {
        {
          id = "model",
          name = "Model",
          category = "model",
          type = "select",
          current_value = "a",
          options = { { value = "a", name = "A" }, { value = "b", name = "B" } },
        },
      },
    }
    session.owner = {
      sessions = { s = session },
      recording = {
        flush = function(_, done)
          flush = done
        end,
      },
    }
    function session:inspect()
      return nvim.deepcopy(self.state)
    end
    function session:on()
      return function() end
    end
    function session:set_config_option_phone(id, value, gate, callback)
      MiniTest.expect.equality({ id, value }, { "model", "b" })
      assert(Gate.prepare_setting(gate, self, id, value))
      self.state.status, options.projection.revision = "configuring", 2
      assert(Gate.check_setting(gate, self, id, value))
      pending = callback
      return 3, nil, true
    end
    function options.projection:page()
      return {}
    end
    local journal = {}
    function journal:run(message, callback)
      reports[#reports + 1] = message
      nvim.schedule(function()
        callback({ type = message.type == "begin" and "begun" or "recorded" })
      end)
    end
    local action = Action.new({
      journal = journal,
      generation = string.rep("09", 16),
      session = session,
      projection = options.projection,
      current = function()
        return true
      end,
      on_terminal = function(outcome)
        terminal = outcome
      end,
      authorize = function(done)
        done({ gate = assert(Gate.registered(options)), release = function() end })
      end,
    })
    MiniTest.finally(function()
      action:dispose()
    end)
    local result
    action:setting(
      { action = 13, operation_id = options.operation_id, expected_revision = 1, payload_hash = options.payload_hash },
      options.setting,
      function(value)
        result = value
      end
    )
    assert(nvim.wait(5000, function()
      return result ~= nil
    end))
    MiniTest.expect.equality({ result.state, #reports }, { "accepted", 2 })
    if scenario == "unconfirmed" then
      assert(pending)(nil, "unconfirmed")
    else
      assert(pending)(session.state.config_options)
    end
    if scenario ~= "unconfirmed" then
      assert(flush ~= nil)
      MiniTest.expect.equality(terminal, nil)
      flush(scenario == "storage_failure" and { code = "storage" } or nil)
    end
    assert(nvim.wait(5000, function()
      return terminal ~= nil
    end))
    if scenario == "confirmed" then
      MiniTest.expect.equality(terminal, "completed")
      MiniTest.expect.equality(type(reports[3].outcome.completed.evidence), "string")
    else
      MiniTest.expect.equality({ terminal, reports[3].outcome }, { "unknown", "unknown" })
    end
  end
end

T["an old phone Stop is fenced as stale after the turn changes"] = function()
  local options = fixture()
  local target = string.rep("ab", 16)
  options.payload_hash = nvim.fn.sha256(string.char(1) .. string.rep(string.char(0xab), 16))
  options.stop_turn_id = target
  local session = options.session
  session.owner = { sessions = { s = session } }
  function session:inspect()
    return { id = "s", status = "running" }
  end
  function session:on()
    return function() end
  end
  function session:stop()
    return false, "turn changed; review it again"
  end
  function options.projection:page()
    return {}
  end
  local journal = {}
  function journal:run(message, callback)
    nvim.schedule(function()
      callback({ type = message.type == "begin" and "begun" or "recorded" })
    end)
  end
  local action = Action.new({
    journal = journal,
    generation = string.rep("09", 16),
    session = session,
    projection = options.projection,
    current = function()
      return true
    end,
    authorize = function(done)
      done({ gate = assert(Gate.registered(options)), release = function() end })
    end,
  })
  MiniTest.finally(function()
    action:dispose()
  end)
  local result
  action:stop(
    { action = 9, operation_id = options.operation_id, expected_revision = 1, payload_hash = options.payload_hash },
    target,
    function(value)
      result = value
    end
  )
  assert(nvim.wait(5000, function()
    return result ~= nil
  end))
  MiniTest.expect.equality({ result.state, result.code }, { "fenced_no_effect", "stale_subject" })
end

T["a queued phone Send reports the durable admission outcome"] = function()
  for _, scenario in ipairs({ "accepted", "full", "unknown", "detached" }) do
    local options = fixture()
    local session, pending, reports = options.session, nil, {}
    session.owner = { sessions = { s = session } }
    session.queue = { state = { uncertain = false } }
    function session:inspect()
      return { id = "s", status = "running" }
    end
    function session:on()
      return function() end
    end
    function session:prompt_phone(text, gate, callback)
      assert(Gate.check(gate, self, text))
      pending = callback
      return "queued"
    end
    function options.projection:page()
      return {}
    end
    local journal = {}
    function journal:run(message, callback)
      reports[#reports + 1] = message
      nvim.schedule(function()
        callback({ type = message.type == "begin" and "begun" or "recorded" })
      end)
    end
    local action = Action.new({
      journal = journal,
      generation = string.rep("09", 16),
      session = session,
      projection = options.projection,
      current = function()
        return true
      end,
      authorize = function(done)
        done({ gate = assert(Gate.registered(options)), release = function() end })
      end,
    })
    MiniTest.finally(function()
      action:dispose()
    end)
    local result
    action:send(
      { action = 3, operation_id = options.operation_id, expected_revision = 1, payload_hash = options.payload_hash },
      "phone",
      function(value)
        result = value
      end
    )
    assert(nvim.wait(5000, function()
      return pending ~= nil
    end))
    nvim.wait(25)
    MiniTest.expect.equality({ result, #reports }, { nil, 1 })
    local detached
    if scenario == "detached" then
      action:detach(function(value)
        detached = value
      end)
      nvim.wait(25)
      MiniTest.expect.equality({ detached, #reports }, { nil, 1 })
    end
    session.queue.state.uncertain = scenario == "unknown"
    local saved = scenario == "accepted" or scenario == "detached"
    assert(pending)(saved and string.rep("ab", 16) or nil, not saved and "queue failed" or nil)
    assert(nvim.wait(5000, function()
      return result ~= nil or detached ~= nil
    end))
    if scenario == "unknown" then
      MiniTest.expect.equality({ result.type, #reports }, { "error", 1 })
    elseif scenario == "detached" then
      MiniTest.expect.equality({ result, detached.state }, { nil, "queued" })
    else
      MiniTest.expect.equality(result.state, scenario == "accepted" and "queued" or "fenced_no_effect")
    end
  end
end

T["cutting the registered receiver socket prevents a later gate check"] = function()
  local options, _, peer = fixture()
  local gate = assert(Gate.registered(options))
  local closed = false
  peer:close(function()
    closed = true
  end)
  assert(nvim.wait(5000, function()
    return closed
  end))
  MiniTest.expect.equality(Gate.check(gate, options.session, "phone"), false)
end

T["a cut gate cannot yield a successful check"] = function()
  local options, peer = fixture()
  local closed = false
  peer:close(function()
    closed = true
  end)
  assert(nvim.wait(5000, function()
    return closed
  end))
  local gate = assert(Gate.new(options))
  MiniTest.expect.equality(Gate.check(gate, options.session, "phone"), false)
  MiniTest.expect.equality(Gate.check(gate, options.session, "phone"), false)
end

T["a dead receiver fails despite its original socket remaining writable"] = function()
  local exited = false
  local child = nvim.system({ "sleep", "30" }, {}, function()
    exited = true
  end)
  MiniTest.finally(function()
    if not exited then
      child:kill(9)
    end
  end)
  local options = fixture(child.pid)
  local gate = assert(Gate.new(options))
  child:kill(9)
  assert(nvim.wait(5000, function()
    return exited
  end))
  MiniTest.expect.equality(Gate.check(gate, options.session, "phone"), false)
end

T["a dead guard fails despite its gate socket remaining writable"] = function()
  local exited = false
  local child = nvim.system({ "sleep", "30" }, {}, function()
    exited = true
  end)
  MiniTest.finally(function()
    if not exited then
      child:kill(9)
    end
  end)
  local options = fixture(nil, child.pid)
  local gate = assert(Gate.new(options))
  child:kill(9)
  assert(nvim.wait(5000, function()
    return exited
  end))
  MiniTest.expect.equality(Gate.check(gate, options.session, "phone"), false)
end

T["an elapsed final interval refuses admission"] = function()
  local options = fixture()
  options.started.centiseconds = options.started.centiseconds - 500
  local gate = assert(Gate.new(options))
  MiniTest.expect.equality(Gate.check(gate, options.session, "phone"), false)
end

T["the check never invokes caller-provided identity or gate callbacks"] = function()
  local options = fixture()
  local called = false
  options.guard_process = {
    alive = function()
      called = true
      return true
    end,
  }
  local gate = assert(Gate.new(options))
  MiniTest.expect.equality(Gate.check(gate, options.session, "phone"), false)
  MiniTest.expect.equality(
    Gate.check({
      check = function()
        called = true
      end,
    }, options.session, "phone"),
    false
  )
  MiniTest.expect.equality(called, false)
end

T["a stale Session revision cannot pass the phone gate"] = function()
  local options = fixture()
  options.session = {}
  options.projection = { revision = 2 }
  options.expected_revision = 1
  local gate = assert(Gate.new(options))
  MiniTest.expect.equality(Gate.check(gate, options.session, "phone"), false)
end

return T
