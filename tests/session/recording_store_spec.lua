local MiniTest = require("mini.test")
local Recording = require("louiselm.session.recording")

---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local directories, processes = {}, {}
local saved_path
local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      if saved_path then
        nvim.env.PATH = saved_path
        saved_path = nil
      end
      for _, process in ipairs(processes) do
        process:kill(9)
        process:wait()
      end
      processes = {}
      for _, directory in ipairs(directories) do
        nvim.fn.delete(directory, "rf")
      end
      directories = {}
    end,
  },
})

local function wait_for(predicate)
  assert(nvim.wait(6000, predicate, 10), "recording callback did not arrive")
end

local function store()
  local directory = nvim.fn.tempname()
  directories[#directories + 1] = directory
  return assert(Recording.new(directory, function()
    assert(not nvim.in_fast_event())
  end))
end

local function prepared(id)
  return {
    id = id or "one",
    agent = "mock",
    provider = "service",
    acp_session_id = "session",
    prepared_at = "2026-09-07T12:00:00Z",
    options = { model = "small", enabled = false },
    model = "small",
  }
end

local function append(writer, record)
  local done, result
  writer:append(record, function(err)
    assert(not nvim.in_fast_event())
    done = true
    result = err
  end)
  wait_for(function()
    return done
  end)
  return result
end

local function query(writer, sql)
  local result = nvim.system({ "sqlite3", "-json", writer.path, sql }, { text = true }):wait()
  assert(result.code == 0, result.stderr)
  return result.stdout == "" and {} or nvim.json.decode(result.stdout)
end

T["custom Session names persist independently for each Agent and ACP identity"] = function()
  local writer = store()
  local function save(agent, id, name)
    local done, result
    writer:save_session_name(agent, id, name, function(err)
      assert(not nvim.in_fast_event())
      done, result = true, err
    end)
    MiniTest.expect.equality(done, nil)
    wait_for(function()
      return done
    end)
    return result
  end
  local function get(reader, agent, id)
    local done, result, err
    reader:session_name(agent, id, function(value, failure)
      assert(not nvim.in_fast_event())
      done, result, err = true, value, failure
    end)
    MiniTest.expect.equality(done, nil)
    wait_for(function()
      return done
    end)
    return result, err
  end
  MiniTest.expect.equality({ get(writer, "agent", "missing") }, {})
  MiniTest.expect.equality(nvim.uv.fs_stat(writer.path), nil)
  MiniTest.expect.equality(save("agent", "same", "quote'\n.shell false"), nil)
  MiniTest.expect.equality(save("other", "same", "Other Agent"), nil)
  MiniTest.expect.equality(save("agent", "second", "Other conversation"), nil)
  local reader = assert(Recording.new(writer.directory, function() end))
  MiniTest.expect.equality(get(reader, "agent", "same"), "quote'\n.shell false")
  MiniTest.expect.equality(get(reader, "other", "same"), "Other Agent")
  MiniTest.expect.equality(get(reader, "agent", "second"), "Other conversation")
  MiniTest.expect.equality(save("agent", "same", "renamed"), nil)
  MiniTest.expect.equality(get(reader, "agent", "same"), "renamed")
  MiniTest.expect.equality(save("agent", "same", "").code, "invalid")
  MiniTest.expect.equality(query(writer, "SELECT COUNT(*) AS n FROM turns")[1].n, 0)
  query(writer, "UPDATE session_names SET name='' WHERE agent='agent'")
  local _, err = get(reader, "agent", "same")
  MiniTest.expect.equality(assert(err).code, "corrupt")
  query(writer, "DROP TABLE session_names; PRAGMA user_version=4;")
  MiniTest.expect.equality({ get(reader, "agent", "same") }, {})
  MiniTest.expect.equality(query(writer, "PRAGMA user_version")[1].user_version, 4)
end

T["routing preferences are private mutable state scoped by Agent and ACP identity"] = function()
  local writer = store()
  local function save(agent, id, preference)
    local done, result
    writer:save_routing_preference(agent, id, preference, function(err)
      assert(not nvim.in_fast_event())
      done, result = true, err
    end)
    MiniTest.expect.equality(done, nil)
    wait_for(function()
      return done
    end)
    return result
  end
  local function get(reader, agent, id)
    local done, result, err
    reader:routing_preference(agent, id, function(value, error_value)
      assert(not nvim.in_fast_event())
      done, result, err = true, value, error_value
    end)
    MiniTest.expect.equality(done, nil)
    wait_for(function()
      return done
    end)
    return result, err
  end
  MiniTest.expect.equality({ get(writer, "agent", "missing") }, {})
  local pinned = { mode = "manual", pair = { model = "quote'\n.shell false", effort = "high" } }
  MiniTest.expect.equality(save("agent", "same", pinned), nil)
  MiniTest.expect.equality(save("other", "same", { mode = "auto" }), nil)
  MiniTest.expect.equality(save("agent", "second", { mode = "auto" }), nil)
  local reader = assert(Recording.new(writer.directory, function() end))
  MiniTest.expect.equality(get(reader, "agent", "same"), pinned)
  MiniTest.expect.equality(get(reader, "other", "same"), { mode = "auto" })
  MiniTest.expect.equality(save("agent", "same", { mode = "auto" }), nil)
  MiniTest.expect.equality(get(reader, "agent", "same"), { mode = "auto" })
  local recovery = { turn_id = "failed-attempt", reason = "delivery_unknown" }
  MiniTest.expect.equality(save("agent", "same", { mode = "auto", recovery = recovery }), nil)
  MiniTest.expect.equality(get(reader, "agent", "same"), { mode = "auto", recovery = recovery })
  pinned.recovery = recovery
  MiniTest.expect.equality(save("agent", "same", pinned), nil)
  MiniTest.expect.equality(get(reader, "agent", "same"), pinned)
  for _, invalid in ipairs({
    { turn_id = "failed", reason = "completed" },
    { turn_id = "", reason = "not_sent" },
    { turn_id = "failed", reason = "turn_failed", prompt = "never record" },
  }) do
    MiniTest.expect.equality(save("agent", "same", { mode = "auto", recovery = invalid }).code, "invalid")
  end
  MiniTest.expect.equality(query(writer, "SELECT COUNT(*) AS n FROM turns")[1].n, 0)
  query(writer, "UPDATE routing_preferences SET preference='broken' WHERE agent='agent'")
  local _, err = get(reader, "agent", "same")
  MiniTest.expect.equality(assert(err).code, "corrupt")
end

T["canonical retries preserve typed options and reject conflicting facts"] = function()
  local writer = store()
  local turn = prepared("quote'\n.quit\0semicolon;")
  turn.options.model = "'); DROP TABLE turns; --\n.shell false"
  MiniTest.expect.equality(append(writer, turn), nil)
  turn.options = { enabled = false, model = turn.options.model }
  MiniTest.expect.equality(append(writer, turn), nil)
  local rows = query(writer, "SELECT hex(id) AS id_hex, options FROM turns")
  MiniTest.expect.equality(#rows, 1)
  MiniTest.expect.equality(
    rows[1].id_hex,
    turn.id:gsub(".", function(byte)
      return string.format("%02X", byte:byte())
    end)
  )
  MiniTest.expect.equality(nvim.json.decode(rows[1].options), turn.options)
  local event = {
    turn_id = turn.id,
    sequence = 1,
    kind = "outcome",
    observed_at = turn.prepared_at,
    data = { outcome = "completed", peer_response = true, usage = { input_tokens = 0, cached_write_tokens = 9 } },
  }
  MiniTest.expect.equality(append(writer, event), nil)
  MiniTest.expect.equality(append(writer, event), nil)
  MiniTest.expect.equality(query(writer, "SELECT COUNT(*) AS n FROM turn_events")[1].n, 1)
  event.data.usage.input_tokens = 10
  MiniTest.expect.equality(append(writer, event).code, "conflict")
  MiniTest.expect.equality(
    nvim.json.decode(query(writer, "SELECT data FROM turn_events")[1].data).usage.input_tokens,
    0
  )
end

T["exit recording and the normal writer retain one identical Disposal fact"] = function()
  local writer = store()
  MiniTest.expect.equality(append(writer, prepared()), nil)
  local outcome = {
    turn_id = "one",
    sequence = 1,
    kind = "outcome",
    observed_at = "2026-12-09T00:00:00Z",
    data = { outcome = "disposed", peer_response = false },
  }
  local normal_done, normal_error, exit_done, exit_error
  writer:append(outcome, function(err)
    normal_done, normal_error = true, err
  end, true)
  assert(writer:record_exit_outcomes(function(err)
    assert(not nvim.in_fast_event())
    exit_done, exit_error = true, err
  end))
  MiniTest.expect.equality(exit_done, nil)
  wait_for(function()
    return normal_done and exit_done
  end)
  MiniTest.expect.equality({ normal_error, exit_error }, {})
  local rows = query(writer, "SELECT data FROM turn_events WHERE turn_id='one' AND kind='outcome'")
  MiniTest.expect.equality(#rows, 1)
  MiniTest.expect.equality(nvim.json.decode(rows[1].data), outcome.data)
end

T["exit recording retains a pending peer-confirmed outcome"] = function()
  local writer = store()
  MiniTest.expect.equality(append(writer, prepared()), nil)
  local outcome = {
    turn_id = "one",
    sequence = 1,
    kind = "outcome",
    observed_at = "2026-12-09T00:00:00Z",
    data = { outcome = "completed", peer_response = true, usage = { input_tokens = 3 } },
  }
  local done, failure, normal_done
  writer:append(outcome, function()
    normal_done = true
  end, true)
  assert(writer:record_exit_outcomes(function(err)
    done, failure = true, err
  end))
  wait_for(function()
    return done and normal_done
  end)
  MiniTest.expect.equality(failure, nil)
  local rows = query(writer, "SELECT data FROM turn_events WHERE turn_id='one' AND kind='outcome'")
  MiniTest.expect.equality(#rows, 1)
  MiniTest.expect.equality(nvim.json.decode(rows[1].data), outcome.data)
end

T["exit recording reports a failed child write on the main loop"] = function()
  local writer = store()
  local done, failure, normal_done
  writer:append({
    turn_id = "missing-prepared-turn",
    sequence = 1,
    kind = "outcome",
    observed_at = "2026-12-09T00:00:00Z",
    data = { outcome = "disposed", peer_response = false },
  }, function()
    normal_done = true
  end, true)
  assert(writer:record_exit_outcomes(function(err)
    assert(not nvim.in_fast_event())
    done, failure = true, err
  end))
  wait_for(function()
    return done and normal_done
  end)
  MiniTest.expect.equality(type(failure), "string")
end

-- Any recorded terminal outcome settles a turn; only a missing one is unresolved.
-- The saved active turn still needs a usable outcome (louiselm-rm0n6).
T["queue reconciliation settles old disposed turns but keeps missing outcomes unresolved"] = function()
  local writer = store()
  local function outcome(id, data)
    MiniTest.expect.equality(append(writer, prepared(id)), nil)
    if data ~= nil then
      MiniTest.expect.equality(
        append(
          writer,
          { turn_id = id, sequence = 1, kind = "outcome", observed_at = "2026-09-07T12:00:00Z", data = data }
        ),
        nil
      )
    end
  end
  local function reconcile(turn_id, options)
    local result
    writer:queue_reconciliation("mock", "session", turn_id, function(unresolved, value, err)
      result = { unresolved = unresolved, outcome = value, err = err }
    end, options)
    wait_for(function()
      return result ~= nil
    end)
    return result
  end
  outcome("disposed", { outcome = "disposed", peer_response = false })
  outcome("completed", { outcome = "completed", peer_response = true })
  MiniTest.expect.equality(reconcile(nil), { unresolved = false })
  MiniTest.expect.equality(reconcile("completed"), { unresolved = false, outcome = "completed" })
  MiniTest.expect.equality(reconcile("disposed"), { unresolved = false, outcome = "disposed" })
  outcome("reported", { outcome = "failed", peer_response = true })
  MiniTest.expect.equality(reconcile("reported"), { unresolved = false, outcome = "failed" })
  outcome("lost", { outcome = "failed", peer_response = false })
  MiniTest.expect.equality(reconcile("lost"), { unresolved = false })
  query(
    writer,
    [[UPDATE turn_events SET sequence=2 WHERE turn_id='lost';
    INSERT INTO turn_events VALUES('lost',1,'dispatch','now','{}');]]
  )
  MiniTest.expect.equality(reconcile("lost"), { unresolved = false, outcome = "interrupted" })
  MiniTest.expect.equality(reconcile("lost", { not_sent = true }), { unresolved = true })
  -- A failed transport write once recorded not_sent before settling as uncertain.
  -- The editor may have exited between those two records.
  outcome("attempt", { outcome = "not_sent", peer_response = false })
  MiniTest.expect.equality(reconcile("attempt"), { unresolved = false })
  query(
    writer,
    [[
    INSERT INTO admission_events VALUES('attempt','settlement','mock','session','now','{"result":"uncertain"}');
  ]]
  )
  MiniTest.expect.equality(reconcile("attempt"), { unresolved = false })
  query(writer, [[UPDATE admission_events SET data='{"result":"not_sent"}' WHERE turn_id='attempt';]])
  MiniTest.expect.equality(reconcile("attempt"), { unresolved = false, outcome = "not_sent" })
  query(writer, [[INSERT INTO turn_events VALUES('attempt',2,'dispatch','now','{}');]])
  MiniTest.expect.equality(reconcile("attempt"), { unresolved = false })
  MiniTest.expect.equality(reconcile("attempt", { not_sent = true }), { unresolved = true })
  outcome("open", nil)
  MiniTest.expect.equality(reconcile(nil), { unresolved = true })
  MiniTest.expect.equality(reconcile("lost"), { unresolved = true })
end

T["reboot review needs the exact dispatch and cannot settle another open turn"] = function()
  local writer = store()
  local function check(id, options, unresolved, outcome)
    local result
    writer:queue_reconciliation("mock", "session", id, function(blocked, value, err)
      result = { blocked, value, err }
    end, options)
    wait_for(function()
      return result ~= nil
    end)
    MiniTest.expect.equality(result, { unresolved, outcome })
  end
  local reboot = { rebooted = true }
  MiniTest.expect.equality(append(writer, prepared("active")), nil)
  check("active", reboot, true)
  local dispatch = {
    turn_id = "active",
    sequence = 1,
    kind = "dispatch",
    observed_at = "2026-09-07T12:00:00Z",
    data = { request_id = 1 },
  }
  MiniTest.expect.equality(append(writer, dispatch), nil)
  check("active", {}, true)
  check("unrelated", reboot, true)
  check("active", reboot, false, "interrupted")
  check(nil, { reviewed_turns = { "active" } }, false)
  MiniTest.expect.equality(append(writer, prepared("other")), nil)
  check("active", reboot, true)
  check(nil, { reviewed_turns = { "active" } }, true)
  check("active", { rebooted = true, reviewed_turns = { "other" } }, true)
  MiniTest.expect.equality(query(writer, "SELECT * FROM turn_events WHERE kind='outcome';"), {})
end

T["cancelling an exit evidence read suppresses its pending callback"] = function()
  local writer = store()
  MiniTest.expect.equality(append(writer, prepared()), nil)
  local called = false
  local cancel = writer:queue_reconciliation("mock", "session", "one", function()
    called = true
  end, { await_exit = true })
  nvim.wait(50)
  cancel()
  nvim.wait(200)
  MiniTest.expect.equality(called, false)
end

T["missing sqlite and corrupt or unsafe files report typed failures"] = function()
  local writer = store()
  saved_path = nvim.env.PATH
  nvim.env.PATH = writer.directory
  MiniTest.expect.equality(append(writer, prepared()).code, "unavailable")
  nvim.env.PATH = saved_path
  saved_path = nil
  local done, recovered
  writer:flush(function(err)
    done = true
    recovered = err
  end)
  wait_for(function()
    return done
  end)
  MiniTest.expect.equality(recovered, nil)
  local corrupt = store()
  assert(nvim.fn.mkdir(corrupt.directory, "p", 448) == 1)
  nvim.fn.writefile({ "not a database" }, corrupt.path)
  assert(nvim.uv.fs_chmod(corrupt.path, 384))
  MiniTest.expect.equality(append(corrupt, prepared()).code, "corrupt")
  local unsafe = store()
  assert(nvim.fn.mkdir(unsafe.directory, "p", 493) == 1)
  -- mkdir applies umask; this fixture must remain unsafe under a private mask.
  assert(nvim.uv.fs_chmod(unsafe.directory, 493))
  MiniTest.expect.equality(assert(nvim.uv.fs_stat(unsafe.directory)).mode % 512, 493)
  MiniTest.expect.equality(append(unsafe, prepared()).code, "permissions")
  assert(nvim.uv.fs_chmod(unsafe.directory, 448))
  assert(nvim.uv.fs_symlink(writer.path, unsafe.path))
  done = false
  unsafe:flush(function(err)
    done = true
    MiniTest.expect.equality(err.code, "permissions")
  end)
  wait_for(function()
    return done
  end)
end

T["locked writes preserve their identity and acknowledge recovery once"] = function()
  local writer = store()
  MiniTest.expect.equality(append(writer, prepared()), nil)
  local held, exited = false, false
  local locker = nvim.system({ "sqlite3", writer.path }, {
    stdin = true,
    stdout = function(_, data)
      if data and data:find("held", 1, true) then
        held = true
      end
    end,
  }, function()
    exited = true
  end)
  processes[#processes + 1] = locker
  locker:write("BEGIN IMMEDIATE;\nSELECT 'held';\n")
  wait_for(function()
    return held
  end)
  local heartbeat = false
  nvim.defer_fn(function()
    heartbeat = true
  end, 20)
  local callbacks = 0
  local err ---@type louiselm.session.RecordingError?
  writer:append(prepared("two"), function(result)
    callbacks = callbacks + 1
    err = result
  end)
  wait_for(function()
    return callbacks == 1
  end)
  MiniTest.expect.equality(heartbeat, true)
  MiniTest.expect.equality(assert(err).code, "locked")
  locker:write("ROLLBACK;\n.quit\n")
  wait_for(function()
    return exited
  end)
  local recovered = false
  writer:flush(function(result)
    assert(result == nil)
    recovered = true
  end)
  wait_for(function()
    return recovered
  end)
  MiniTest.expect.equality(callbacks, 1)
  MiniTest.expect.equality(query(writer, "SELECT COUNT(*) AS n FROM turns")[1].n, 2)
end

T["incomplete turns have no invented terminal or telemetry facts"] = function()
  local writer = store()
  MiniTest.expect.equality(append(writer, prepared()), nil)
  MiniTest.expect.equality(
    append(writer, {
      turn_id = "one",
      sequence = 1,
      kind = "dispatch",
      observed_at = "2026-09-07T12:00:01Z",
      data = { request_id = 3, prompt = "never stored" },
    }),
    nil
  )
  local rows = query(writer, "SELECT kind, data FROM turn_events")
  MiniTest.expect.equality(rows, { { kind = "dispatch", data = '{"request_id":3}' } })
  MiniTest.expect.equality(
    append(writer, {
      turn_id = "one",
      sequence = 2,
      kind = "outcome",
      observed_at = "2026-09-07T12:00:02Z",
      data = { outcome = "completed", peer_response = true, usage = { input_tokens = -1 } },
    }).code,
    "invalid"
  )
  MiniTest.expect.equality(#query(writer, "SELECT * FROM turn_events"), 1)
  local rejected
  writer:flush(function(err)
    rejected = err
  end)
  wait_for(function()
    return rejected ~= nil
  end)
  MiniTest.expect.equality(rejected.code, "invalid")
end

T["a qualified admission cannot be persisted without its selection proof"] = function()
  local writer = store()
  local record = {
    kind = "admission",
    turn_id = "one",
    agent = "mock",
    acp_session_id = "session",
    observed_at = "2026-09-07T12:00:00Z",
    phase = "decision",
    data = { origin = "auto", reason = "qualified", requested = { model = "small" } },
  }
  MiniTest.expect.equality(append(writer, record).code, "invalid")
end

T["refuses unsafe journals and future schemas before adding facts"] = function()
  local writer = store()
  MiniTest.expect.equality(append(writer, prepared()), nil)
  assert(nvim.uv.fs_symlink(writer.path, writer.path .. "-journal"))
  MiniTest.expect.equality(append(writer, prepared("two")).code, "permissions")
  assert(nvim.uv.fs_unlink(writer.path .. "-journal"))
  local changed = nvim.system({ "sqlite3", writer.path, "PRAGMA user_version=999;" }, { text = true }):wait()
  assert(changed.code == 0, changed.stderr)
  local err
  writer:flush(function(value)
    err = value
  end)
  wait_for(function()
    return err ~= nil
  end)
  MiniTest.expect.equality(err.code, "corrupt")
  MiniTest.expect.equality(query(writer, "SELECT COUNT(*) AS n FROM turns")[1].n, 1)
end

local function read_history(writer, agent, session_id)
  local done, records, failure
  writer:usage_history(agent or "mock", session_id or "session", function(result, err)
    assert(not nvim.in_fast_event())
    records, failure, done = result, err, true
  end)
  wait_for(function()
    return done
  end)
  return records, failure
end

T["history queries are read-only, scoped, and preserve missing measurements"] = function()
  local writer = store()
  MiniTest.expect.equality(read_history(writer), {})
  MiniTest.expect.equality(nvim.uv.fs_stat(writer.directory), nil)
  for index, identity in ipairs({ "session", "session'\n.quit", "another" }) do
    local turn = prepared(tostring(index))
    turn.acp_session_id = identity
    assert(append(writer, turn) == nil)
    assert(append(writer, {
      turn_id = turn.id,
      sequence = 1,
      kind = "dispatch",
      observed_at = turn.prepared_at,
      data = { request_id = index, transcript_turn = 2 },
    }) == nil)
  end
  assert(append(writer, prepared("old-without-association")) == nil)
  assert(append(writer, {
    turn_id = "1",
    sequence = 2,
    kind = "outcome",
    observed_at = "now",
    data = { outcome = "completed", peer_response = true, usage = { input_tokens = 0 } },
  }) == nil)
  MiniTest.expect.equality(read_history(writer), { { id = "1", turn = 2, usage = { input_tokens = 0 } } })
  MiniTest.expect.equality(read_history(writer, "mock", "session'\n.quit"), { { id = "2", turn = 2 } })
  MiniTest.expect.equality(read_history(writer, "other"), {})
  MiniTest.expect.equality(query(writer, "SELECT count(*) AS n FROM turns")[1].n, 4)
end

T["history reports corrupt, unsafe, missing-executable and invalid-identity failures"] = function()
  local writer = store()
  assert(append(writer, prepared()) == nil)
  saved_path = nvim.env.PATH
  nvim.env.PATH = writer.directory
  MiniTest.expect.equality(select(2, read_history(writer)).code, "unavailable")
  nvim.env.PATH, saved_path = saved_path, nil
  MiniTest.expect.equality(select(2, read_history(writer, "")).code, "invalid")
  assert(nvim.uv.fs_chmod(writer.path, 420))
  MiniTest.expect.equality(select(2, read_history(writer)).code, "permissions")
  assert(nvim.uv.fs_chmod(writer.path, 384))
  nvim.fn.writefile({ "broken" }, writer.path)
  MiniTest.expect.equality(select(2, read_history(writer)).code, "corrupt")
  MiniTest.expect.equality(nvim.fn.readfile(writer.path), { "broken" })
end

---Read one usage report and fail the test unless it settles.
local function report(start)
  local done, result, failure
  start(function(value, err)
    assert(not nvim.in_fast_event())
    done, result, failure = true, value, err
  end)
  wait_for(function()
    return done
  end)
  return result, failure
end

T["reports read a store from before the import tables without changing it"] = function()
  local writer = store()
  assert(append(writer, prepared()) == nil)
  assert(append(writer, {
    turn_id = "one",
    sequence = 1,
    kind = "dispatch",
    observed_at = "2026-09-07T12:00:01Z",
    data = { request_id = 1 },
  }) == nil)
  local function turns()
    return assert(report(function(callback)
      writer:usage_query({}, callback)
    end)).summary.turns
  end
  MiniTest.expect.equality(turns(), 1)
  query(
    writer,
    "DROP TABLE import_options; DROP TABLE import_turns; DROP TABLE import_withdrawals;"
      .. " DROP TABLE import_batches; PRAGMA user_version=5;"
  )
  MiniTest.expect.equality(turns(), 1)
  MiniTest.expect.equality(query(writer, "PRAGMA user_version")[1].user_version, 5)
  -- Editors from before the removal refuse version 7 without these tables.
  assert(append(writer, prepared("two")) == nil)
  MiniTest.expect.equality(query(writer, "PRAGMA user_version")[1].user_version, 7)
  MiniTest.expect.equality(
    query(writer, "SELECT name FROM sqlite_schema WHERE type='table' AND name GLOB 'import_*' ORDER BY name"),
    {
      { name = "import_batches" },
      { name = "import_options" },
      { name = "import_turns" },
      { name = "import_withdrawals" },
    }
  )
end

T["imported history stops reports but never recording, replay or a saved queue"] = function()
  local writer = store()
  local function live(id, sequence, kind, data)
    assert(append(writer, {
      turn_id = id,
      sequence = sequence,
      kind = kind,
      observed_at = "2026-09-07T12:00:01Z",
      data = data,
    }) == nil)
  end
  assert(append(writer, prepared()) == nil)
  live("one", 1, "dispatch", { request_id = 1, transcript_turn = 1 })
  live("one", 2, "outcome", { outcome = "completed", peer_response = true })
  -- The same rows an older version wrote, without an observed completion.
  local imported = "import:sha256:aa:bb"
  assert(append(writer, prepared(imported)) == nil)
  live(imported, 1, "dispatch", { request_id = 2, transcript_turn = 2 })
  local reports = {
    function(callback)
      writer:usage_query({}, callback)
    end,
    function(callback)
      writer:usage_summaries({
        { agent = "mock", provider = "service", options = { model = "small", enabled = false } },
      }, callback)
    end,
  }
  for _, start in ipairs(reports) do
    local result, failure = report(start)
    MiniTest.expect.equality(result, nil)
    MiniTest.expect.equality(assert(failure).code, "corrupt")
    MiniTest.expect.equality(failure.message:find("imported by an older LouiseLM", 1, true) ~= nil, true)
  end
  assert(append(writer, prepared("two")) == nil)
  live("two", 1, "dispatch", { request_id = 3, transcript_turn = 3 })
  live("two", 2, "outcome", { outcome = "completed", peer_response = true })
  MiniTest.expect.equality(read_history(writer), { { id = "one", turn = 1 }, { id = "two", turn = 3 } })
  local unresolved = report(function(callback)
    writer:queue_reconciliation("mock", "session", "two", function(blocked, _, err)
      callback(blocked, err)
    end)
  end)
  MiniTest.expect.equality(unresolved, false)
  query(
    writer,
    "DELETE FROM turn_events WHERE turn_id='" .. imported .. "'; DELETE FROM turns WHERE id='" .. imported .. "'"
  )
  MiniTest.expect.equality(assert(report(reports[1])).summary.turns, 2)
end

return T
