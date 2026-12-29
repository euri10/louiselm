local MiniTest = require("mini.test")
local Session = require("louiselm.session")
local Chat = require("louiselm.ui.chat")
local Decisions = require("louiselm.ui.chat.decisions")

---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

local function wait_for(predicate)
  assert(nvim.wait(10000, predicate, 10), "queue transition did not finish")
end

local function fixture(directory, load_id, mode, interaction_file, permission_policy)
  directory = directory or nvim.fn.tempname()
  local root = nvim.fn.getcwd()
  local definition = {
    provider = "test",
    command = nvim.v.progpath,
    args = {
      "--headless",
      "--noplugin",
      "-u",
      root .. "/tests/mock/init.lua",
      "-c",
      "lua require('louiselm.dev.mock_agent').run()",
    },
    env = { LOUISELM_MOCK_MODE = mode or "permission", LOUISELM_MOCK_INTERACTION_FILE = interaction_file },
  }
  local api = assert(Session.new({ mock = definition, other = nvim.deepcopy(definition) }, nil, {
    usage_directory = directory,
  }))
  MiniTest.finally(function()
    for _, id in ipairs(api:list_sessions()) do
      local owned = api:get_session(id)
      if owned ~= nil and owned:queue_inspect().uncertain then
        assert(owned:abandon())
      end
    end
    local disposed, disposal_error
    assert(api:dispose(function(ok, err)
      disposed, disposal_error = ok, err
    end))
    wait_for(function()
      return disposed ~= nil
    end)
    assert(disposed, disposal_error)
    local done
    api:flush_recording(function()
      done = true
    end)
    wait_for(function()
      return done
    end)
    nvim.fn.delete(directory, "rf")
  end)
  local options = { cwd = root, permission_policy = permission_policy }
  local session = load_id and assert(api:load_session("mock", load_id, options))
    or assert(api:create_session("mock", options))
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  return api, session
end

local function admit(session, prompt)
  local complete, id, failure
  assert(session:enqueue(prompt, function(accepted, err)
    complete, id, failure = true, accepted, err
  end))
  wait_for(function()
    return complete
  end)
  return id, failure
end

local function change(start)
  local complete, changed, failure
  assert(start(function(ok, err)
    complete, changed, failure = true, ok, err
  end))
  wait_for(function()
    return complete
  end)
  return changed, failure
end

local function recording_mode(directory, mode)
  nvim.fn.mkdir(directory, "p", 448)
  assert(nvim.uv.fs_chmod(directory, mode))
  MiniTest.expect.equality(assert(nvim.uv.fs_stat(directory)).mode % 512, mode)
end

local function held_entry(session, previous)
  wait_for(function()
    local queue = session:queue_inspect()
    return queue.paused and not queue.pending and queue.active_status == "not_sent" and queue.active_turn_id ~= previous
  end)
  local queue = session:queue_inspect()
  assert(queue.reason:find("0700", 1, true), queue.reason)
  return queue
end

T["Continue retries only the frozen instruction after recording is repaired"] = function()
  local directory = nvim.fn.tempname()
  local _, session = fixture(directory, nil, "echo")
  MiniTest.finally(function()
    recording_mode(directory, 448)
  end)
  local dispatched = {}
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched[#dispatched + 1] = event.data
    end
  end)
  local context = { label = "selection", text = "original selection" }
  local prompt = { { type = "text", text = context.text }, { type = "text", text = "review this" } }
  recording_mode(directory, 511)
  assert(session:enqueue(prompt, function(id, err)
    assert(id, err)
  end, { workload = "review" }, "review this", { context }))
  local held = held_entry(session)
  MiniTest.expect.equality(held.active.contexts, { context })
  MiniTest.expect.equality(#held.active.prompt, 2)
  assert(change(function(callback)
    return session:queue_continue(held.revision, callback)
  end))
  local again = held_entry(session, held.active_turn_id)
  MiniTest.expect.equality(again.active, held.active)
  MiniTest.expect.equality(dispatched, {})
  recording_mode(directory, 448)
  assert(change(function(callback)
    return session:queue_continue(again.revision, callback)
  end))
  wait_for(function()
    local queue = session:queue_inspect()
    return queue.active == nil and not queue.pending
  end)
  MiniTest.expect.equality(#dispatched, 1)
  MiniTest.expect.equality(dispatched[1].prompt, held.active.prompt)
  MiniTest.expect.equality(dispatched[1].queue_entry, held.active)
  assert(dispatched[1].turn_id ~= again.active_turn_id)
end

T["Continue keeps a held entry ahead of all twenty waiting places"] = function()
  local directory = nvim.fn.tempname()
  local _, session = fixture(directory, nil, "hold")
  recording_mode(directory, 511)
  local first = assert(admit(session, "first"))
  local held = held_entry(session)
  recording_mode(directory, 448)
  for index = 1, 20 do
    assert(admit(session, "waiting " .. index))
  end
  local full = session:queue_inspect()
  local ok, err = change(function(callback)
    return session:queue_continue(held.revision, callback)
  end)
  MiniTest.expect.equality({ ok, err }, { false, "queue changed; review it again" })
  assert(change(function(callback)
    return session:queue_continue(full.revision, callback)
  end))
  wait_for(function()
    return session:queue_inspect().active_status == "dispatched"
  end)
  local sent = session:queue_inspect()
  MiniTest.expect.equality(sent.active.id, first)
  MiniTest.expect.equality(sent.entries, full.entries)
  ok, err = change(function(callback)
    return session:queue_continue(sent.revision, callback)
  end)
  MiniTest.expect.equality({ ok, err }, { false, "active queue entry has not settled" })
end

T["a new Send during Continue stays behind the held instruction"] = function()
  local directory = nvim.fn.tempname()
  local _, session = fixture(directory, nil, "echo")
  recording_mode(directory, 511)
  assert(admit(session, "first"))
  local held = held_entry(session)
  recording_mode(directory, 448)
  local order = {}
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      order[#order + 1] = event.data.display_text
    end
  end)
  assert(session:queue_continue(held.revision, function(ok, err)
    assert(ok, err)
  end))
  assert(admit(session, "second"))
  wait_for(function()
    local queue = session:queue_inspect()
    return not queue.pending and queue.active == nil and #queue.entries == 0
  end)
  MiniTest.expect.equality(order, { "first", "second" })
end

T["a forged phone queue gate cannot change waiting work"] = function()
  local _, session = fixture()
  session.queue = assert(require("louiselm.session.queue").new(session, session.owner.queue_store))
  session.queue:pause("review")
  local entry = assert(admit(session, "waiting"))
  local revision = session:queue_inspect().revision
  local changed = change(function(callback)
    return session:queue_phone({ action = 5, id = entry, payload = string.char(1) }, revision, {}, {}, callback)
  end)
  MiniTest.expect.equality(changed, false)
  MiniTest.expect.equality(session:queue_inspect().entries[1].id, entry)
  MiniTest.expect.equality(session:queue_inspect().revision, revision)
end

T["removing a queued phone Send retains its exact payload-free outcome"] = function()
  local _, session = fixture()
  session.queue = assert(require("louiselm.session.queue").new(session, session.owner.queue_store))
  session.queue:pause("review")
  local text = "private queued instruction"
  local identity = {
    operation_id = string.rep("01", 16),
    controller_id = string.rep("02", 16),
    subject_id = string.rep("03", 16),
    grant_id = string.rep("04", 16),
    grant_revision = 1,
    period_id = string.rep("05", 16),
    receiver_identity = string.rep("06", 32),
    action = 3,
    expected_revision = 1,
    recorded_at_ms = 1,
    payload_hash = nvim.fn.sha256(string.char(1) .. text),
    project = nvim.fn.getcwd(),
    agent = "mock",
  }
  local origin = {
    grant_id = identity.grant_id,
    grant_revision = 1,
    receiver_identity = identity.receiver_identity,
    action_identity = identity,
  }
  local entry
  assert(session.queue:enqueue(text, nil, text, {}, function(id)
    entry = id
  end, origin))
  wait_for(function()
    return entry ~= nil
  end)
  assert(change(function(callback)
    return session:queue_cancel(entry, session:queue_inspect().revision, callback)
  end))
  local state = session:queue_inspect()
  MiniTest.expect.equality(#state.entries, 0)
  local store = session.owner.queue_store
  local function next_report()
    local done, report, err
    store:next_phone_report(0, function(value, cause)
      done, report, err = true, value, cause
    end)
    wait_for(function()
      return done
    end)
    assert(err == nil, err)
    return report
  end
  local queued = assert(next_report())
  MiniTest.expect.equality({ queued.identity, queued.entry_id, queued.outcome }, { identity, entry, "queued" })
  local acknowledged
  store:ack_phone_report(queued.outbox_id, function(err)
    assert(err == nil, err)
    acknowledged = true
  end)
  wait_for(function()
    return acknowledged
  end)
  local removed = assert(next_report())
  MiniTest.expect.equality({ removed.identity, removed.entry_id, removed.outcome }, { identity, entry, "removed" })
  MiniTest.expect.equality(nvim.json.encode(removed):find(text, 1, true), nil)
  local reloaded = require("louiselm.session.queue_store").new(store.directory)
  local persisted
  reloaded:next_phone_report(0, function(value)
    persisted = value
  end)
  wait_for(function()
    return persisted ~= nil
  end)
  MiniTest.expect.equality(persisted, removed)
end

T["Disposal records removed queued phone Sends in the durable outbox"] = function()
  local _, session = fixture()
  session.queue = assert(require("louiselm.session.queue").new(session, session.owner.queue_store))
  session.queue:pause("review")
  local text = "private disposal instruction"
  local identity = {
    operation_id = string.rep("11", 16),
    controller_id = string.rep("12", 16),
    subject_id = string.rep("13", 16),
    grant_id = string.rep("14", 16),
    grant_revision = 1,
    period_id = string.rep("15", 16),
    receiver_identity = string.rep("16", 32),
    action = 3,
    expected_revision = 1,
    recorded_at_ms = 1,
    payload_hash = nvim.fn.sha256(string.char(1) .. text),
    project = nvim.fn.getcwd(),
    agent = "mock",
  }
  local origin = {
    grant_id = identity.grant_id,
    grant_revision = 1,
    receiver_identity = identity.receiver_identity,
    action_identity = identity,
  }
  local entry
  assert(session.queue:enqueue(text, nil, text, {}, function(id)
    entry = id
  end, origin))
  wait_for(function()
    return entry ~= nil
  end)
  local store = session.owner.queue_store
  local first
  store:next_phone_report(0, function(value)
    first = value
  end)
  wait_for(function()
    return first ~= nil
  end)
  MiniTest.expect.equality(first.outcome, "queued")
  local acknowledged
  store:ack_phone_report(first.outbox_id, function(err)
    assert(err == nil, err)
    acknowledged = true
  end)
  wait_for(function()
    return acknowledged
  end)
  local disposed
  assert(session:dispose("test", function(ok)
    disposed = ok
  end))
  wait_for(function()
    return disposed ~= nil
  end)
  assert(disposed)
  local finished, report
  store:next_phone_report(0, function(value)
    finished, report = true, value
  end)
  wait_for(function()
    return finished
  end)
  assert(report ~= nil, "Disposal lost the queued Send outcome")
  MiniTest.expect.equality({ report.identity, report.entry_id, report.outcome }, { identity, entry, "removed" })
end

T["restart retains unknown phone dispatch evidence without adopting the unresolved queue"] = function()
  local _, session = fixture()
  local text = "private active instruction"
  local identity = {
    operation_id = string.rep("21", 16),
    controller_id = string.rep("22", 16),
    subject_id = string.rep("23", 16),
    grant_id = string.rep("24", 16),
    grant_revision = 1,
    period_id = string.rep("25", 16),
    receiver_identity = string.rep("26", 32),
    action = 3,
    expected_revision = 1,
    recorded_at_ms = 1,
    payload_hash = nvim.fn.sha256(string.char(1) .. text),
    project = nvim.fn.getcwd(),
    agent = "mock",
  }
  local origin = {
    grant_id = identity.grant_id,
    grant_revision = 1,
    receiver_identity = identity.receiver_identity,
    action_identity = identity,
  }
  local id, turn = string.rep("27", 16), string.rep("28", 16)
  local state = {
    revision = 1,
    entries = {},
    paused = false,
    uncertain = false,
    active = { id = id, prompt = text, display_text = text, contexts = {}, phone_origin = origin },
    active_status = "dispatched",
    active_turn_id = turn,
  }
  local owner_state = session:inspect()
  local snapshot = {
    queue_id = string.rep("29", 16),
    agent = owner_state.agent,
    acp_session_id = owner_state.acp_session_id,
    working_dir = owner_state.working_dir,
    agent_running = true,
    state = state,
  }
  local store = session.owner.queue_store
  local saved
  store:save(snapshot.queue_id, 0, snapshot, function(err)
    assert(err == nil, err)
    saved = true
  end)
  wait_for(function()
    return saved
  end)
  local owner_dead = store.owner_dead
  store.owner_dead = function(_, _, callback)
    nvim.schedule(function()
      callback(true)
    end)
  end
  MiniTest.finally(function()
    store.owner_dead = owner_dead
  end)
  local restored = assert(require("louiselm.session.queue").restore(session, store, { snapshot }))
  local reconciled
  restored:reconcile(snapshot, function()
    reconciled = true
  end)
  wait_for(function()
    return reconciled
  end)
  local read, report
  store:next_phone_report(0, function(value)
    read, report = true, value
  end)
  wait_for(function()
    return read
  end)
  assert(report ~= nil, "restart lost the uncertain Send outcome")
  MiniTest.expect.equality({ report.identity, report.entry_id, report.outcome }, { identity, id, "unknown" })
  MiniTest.expect.equality(restored:inspect().revision, 1)
  MiniTest.expect.equality(session:inspect().current_turn, 0)
end

T["phone work waits when its durable authority cannot be checked"] = function()
  local _, session = fixture()
  session.queue = assert(require("louiselm.session.queue").new(session, session.owner.queue_store))
  local accepted
  local origin = { grant_id = string.rep("01", 16), grant_revision = 1, receiver_identity = string.rep("02", 32) }
  assert(session.queue:enqueue("phone text", nil, "phone text", {}, function(id)
    accepted = id
  end, origin))
  wait_for(function()
    return accepted ~= nil and (session:queue_inspect().paused or session:inspect().current_turn > 0)
  end)
  local queue = session:queue_inspect()
  MiniTest.expect.equality(session:inspect().current_turn, 0)
  MiniTest.expect.equality(queue.paused, true)
  MiniTest.expect.equality(queue.entries[1].phone_origin, origin)
  MiniTest.expect.equality(queue.entries[1].display_text, "phone text")
  local restored = assert(require("louiselm.session.queue").restore(session, session.owner.queue_store, {
    { queue_id = session.queue.id, state = queue },
  }))
  MiniTest.expect.equality(restored:inspect().entries[1].phone_origin, origin)
  MiniTest.expect.equality(restored:inspect().paused, true)
  MiniTest.expect.equality(restored:inspect().uncertain, true)
end

T["another Session progresses while phone queue authority is pending"] = function()
  local api, first = fixture()
  local second = assert(api:create_session("other", { cwd = nvim.fn.getcwd() }))
  wait_for(function()
    return second:inspect().status == "ready"
  end)
  first.queue = assert(require("louiselm.session.queue").new(first, first.owner.queue_store))
  local pending, accepted
  first.phone_queue_authorizers = {
    [{}] = function()
      return false
    end,
    [{}] = function(_, deliver)
      pending = deliver
      return true
    end,
  }
  local origin = { grant_id = string.rep("01", 16), grant_revision = 1, receiver_identity = string.rep("02", 32) }
  assert(first.queue:enqueue("phone text", nil, "phone text", {}, function(id)
    accepted = id
  end, origin))
  wait_for(function()
    return pending ~= nil and accepted ~= nil
  end)
  assert(admit(second, "independent desktop text"))
  wait_for(function()
    return second:inspect().current_turn == 1
  end)
  MiniTest.expect.equality(first:inspect().current_turn, 0)
  assert(pending)(nil)
  wait_for(function()
    return first:queue_inspect().paused
  end)
  MiniTest.expect.equality(first:queue_inspect().entries[1].display_text, "phone text")
end

T["a refused phone owner cannot mask another current owner"] = function()
  local _, session = fixture()
  session.queue = assert(require("louiselm.session.queue").new(session, session.owner.queue_store))
  local owners = { [{}] = function() end, [{}] = function() end }
  local ordered = {}
  for owner in pairs(owners) do
    ordered[#ordered + 1] = owner
  end
  local calls, pending = 0, nil
  owners[ordered[1]] = function(_, deliver)
    calls = calls + 1
    nvim.schedule(function()
      deliver(nil)
    end)
    return true
  end
  owners[ordered[2]] = function(_, deliver)
    calls, pending = calls + 1, deliver
    return true
  end
  session.phone_queue_authorizers = owners
  local origin = { grant_id = string.rep("01", 16), grant_revision = 1, receiver_identity = string.rep("02", 32) }
  assert(session.queue:enqueue("reviewable phone text", nil, "reviewable phone text", {}, function() end, origin))
  wait_for(function()
    return pending ~= nil
  end)
  MiniTest.expect.equality(calls, 2)
  MiniTest.expect.equality(session:inspect().current_turn, 0)
  assert(pending)(nil)
  wait_for(function()
    return session:queue_inspect().paused
  end)
  MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "reviewable phone text")
end

local function needs_owner_identity()
  require("needs_linux")("boot ID and PID namespace to verify the previous queue owner")
end

local function crash_editor(directory, settled, graceful, replacement_phase, before_exit)
  local output = ""
  local process = nvim.system({
    "python3",
    "tests/fixtures/queue_crash.py",
    nvim.v.progpath,
    directory,
    settled and "1" or "0",
    graceful and "1" or "0",
    replacement_phase or "",
  }, {
    stdin = true,
    text = true,
    stdout = function(_, data)
      output = output .. (data or "")
    end,
  })
  MiniTest.finally(function()
    if not process:is_closing() then
      process:write("crash\n")
      process:write(nil)
      process:wait(5000)
    end
  end)
  assert(
    nvim.wait(25000, function()
      return output:find("READY", 1, true) ~= nil
    end, 10),
    "old editor did not prepare its queue"
  )
  local acp_id = nvim.fn.readfile(directory .. "/ready")[1]
  if before_exit then
    before_exit(acp_id)
    assert(nvim.fn.writefile({}, directory .. "/quit") == 0)
  end
  if not graceful then
    process:write("crash\n")
  end
  process:write(nil)
  local result = process:wait(10000)
  assert(result.code == 0, result.stderr)
  return acp_id
end

T["a recording failure before the first turn survives a restart with its context"] = function()
  needs_owner_identity()
  local directory = nvim.fn.tempname()
  local acp_id = crash_editor(directory, false, false, "recording_failure")
  recording_mode(directory, 448)
  local _, restored = fixture(directory, acp_id, "echo")
  local queue = restored:queue_inspect()
  MiniTest.expect.equality(queue.active_status, "not_sent")
  MiniTest.expect.equality(queue.active.contexts, { { label = "selection", text = "selection" } })
  MiniTest.expect.equality(queue.paused, true)
  MiniTest.expect.equality(restored:inspect().current_turn, 0)
  local prompts = {}
  restored:on(function(event)
    if event.type == "prompt_dispatched" then
      prompts[#prompts + 1] = event.data.prompt
    end
  end)
  assert(change(function(callback)
    return restored:queue_continue(queue.revision, callback)
  end))
  wait_for(function()
    return restored:queue_inspect().active == nil
  end)
  MiniTest.expect.equality(prompts, { { { type = "text", text = "selection" }, { type = "text", text = "review" } } })
end

T["a saved dispatch cannot be continued even with a contradictory not_sent record"] = function()
  needs_owner_identity()
  local directory = nvim.fn.tempname()
  local acp_id = crash_editor(directory, false, false, "disposed_active")
  local result = nvim
    .system({
      "sqlite3",
      directory .. "/turns.sqlite3",
      "UPDATE turn_events SET data=json_set(data,'$.outcome','not_sent') WHERE kind='outcome'; SELECT changes();",
    }, { text = true })
    :wait()
  assert(result.code == 0 and result.stdout == "1\n", result.stderr)
  local _, restored = fixture(directory, acp_id, "echo")
  local queue = restored:queue_inspect()
  MiniTest.expect.equality(queue.active_status, "dispatched")
  MiniTest.expect.equality(queue.uncertain, true)
  MiniTest.expect.equality(
    { restored:queue_continue(queue.revision, function() end) },
    { false, "saved queue has unresolved turn outcomes" }
  )
end

T["queue waits for a typed interaction without answering it"] = function()
  local _, session = fixture(nil, nil, "echo", nvim.fn.getcwd() .. "/tests/fixtures/grok_ask_user_question.json")
  local interactions, dispatched = {}, {}
  session:on(function(event)
    if event.type == "interaction_requested" then
      assert(event.claim())
      interactions[#interactions + 1] = event
    elseif event.type == "prompt_dispatched" then
      dispatched[#dispatched + 1] = event.data
    end
  end)
  assert(session:prompt("active"))
  wait_for(function()
    return #interactions == 1
  end)
  assert(admit(session, "after the answer"))
  nvim.wait(50)
  MiniTest.expect.equality(#dispatched, 1)
  MiniTest.expect.equality(#session:queue_inspect().entries, 1)
  assert(interactions[1].respond({ outcome = "cancelled" }))
  wait_for(function()
    return #dispatched == 2 and #interactions == 2
  end)
  MiniTest.expect.equality(dispatched[2].display_text, "after the answer")
end

T["another Session can dispatch while the first queue waits"] = function()
  local api, first = fixture()
  local second = assert(api:create_session("other", { cwd = nvim.fn.getcwd() }))
  wait_for(function()
    return second:inspect().status == "ready"
  end)
  local first_wait, second_wait
  first:on(function(event)
    if event.type == "permission_requested" then
      first_wait = event
    end
  end)
  second:on(function(event)
    if event.type == "permission_requested" then
      second_wait = event
    end
  end)
  assert(first:prompt("first active"))
  wait_for(function()
    return first_wait ~= nil
  end)
  assert(admit(first, "first waiting"))
  assert(admit(second, "independent work"))
  wait_for(function()
    return second_wait ~= nil
  end)
  MiniTest.expect.equality(first:inspect().current_turn, 1)
  MiniTest.expect.equality(first:queue_inspect().entries[1].display_text, "first waiting")
  MiniTest.expect.equality(second:inspect().current_turn, 1)
  MiniTest.expect.equality(second:queue_inspect().active.display_text, "independent work")
end

T["Chat freezes distinct busy submissions while a typed permission waits"] = function()
  local api, session = fixture()
  local permissions, dispatched = {}, {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    elseif event.type == "prompt_dispatched" then
      dispatched[#dispatched + 1] = event.data
    end
  end)
  local decisions = Decisions.new({
    is_visible = function()
      return false
    end,
    is_live = function()
      return true
    end,
    report_error = function() end,
    resolved = function() end,
  })
  local chat = assert(Chat.new(api, {
    markdown_highlighting = false,
    start_insert_on_switch = false,
    decisions = decisions,
  }))
  MiniTest.finally(function()
    chat:dispose()
    decisions:dispose()
  end)
  assert(session:prompt("active"))
  wait_for(function()
    return #permissions == 1
  end)
  assert(chat:attach(session))
  assert(chat:queue_context({ label = "first", text = "first context" }))
  assert(chat:submit("first waiting"))
  wait_for(function()
    return #session:queue_inspect().entries == 1
  end)
  assert(chat:queue_context({ label = "second", text = "second context" }))
  assert(chat:submit("second waiting"))
  assert(
    nvim.wait(10000, function()
      return #session:queue_inspect().entries == 2
    end, 10),
    nvim.inspect(session:queue_inspect())
  )
  local view = chat.views[session:inspect().id]
  view.renderer:replace_prompt("private draft")
  MiniTest.expect.equality(#dispatched, 1)
  MiniTest.expect.equality({ session:prompt("direct while busy") }, { nil, "session is not ready" })

  assert(permissions[1].respond({ outcome = { outcome = "selected", optionId = "allow-once" } }))
  wait_for(function()
    return #permissions == 2 and #dispatched == 2
  end)
  MiniTest.expect.equality(dispatched[2].prompt, {
    { type = "text", text = "first context" },
    { type = "text", text = "first waiting" },
  })
  MiniTest.expect.equality(view.renderer:prompt_text(), "private draft")
  assert(permissions[2].respond({ outcome = { outcome = "selected", optionId = "allow-once" } }))
  wait_for(function()
    return #permissions == 3 and #dispatched == 3
  end)
  MiniTest.expect.equality(dispatched[3].prompt, {
    { type = "text", text = "second context" },
    { type = "text", text = "second waiting" },
  })
  MiniTest.expect.equality(view.renderer:prompt_text(), "private draft")
end

T["Chat retains its first accepted instruction while it is awaiting a decision"] = function()
  local api, session = fixture()
  local permissions = {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    end
  end)
  local decisions = Decisions.new({
    is_visible = function()
      return false
    end,
    is_live = function()
      return true
    end,
    report_error = function() end,
    resolved = function() end,
  })
  local chat =
    assert(Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false, decisions = decisions }))
  MiniTest.finally(function()
    chat:dispose()
    decisions:dispose()
  end)
  assert(chat:attach(session))
  assert(chat:submit("first instruction"))
  wait_for(function()
    return #permissions == 1
  end)
  local state = session:queue_inspect()
  MiniTest.expect.equality(state.active and state.active.display_text, "first instruction")
  assert(chat:submit("second instruction"))
  wait_for(function()
    return #session:queue_inspect().entries == 1
  end)
  MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "second instruction")
end

T["successive Sends during durable admission keep their order and leave a fresh draft"] = function()
  local api, session = fixture()
  local permission
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)
  assert(session:prompt("active"))
  wait_for(function()
    return permission ~= nil
  end)
  local chat = assert(Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(chat:submit("first"))
  assert(chat:submit("second"))
  wait_for(function()
    return #session:queue_inspect().entries == 2
  end)
  local entries = session:queue_inspect().entries
  MiniTest.expect.equality({ entries[1].display_text, entries[2].display_text }, { "first", "second" })
  MiniTest.expect.equality(chat.views[session:inspect().id].renderer:prompt_text(), "")
end

local MISSING_SQLITE = "sqlite3 is unavailable on PATH. Restore it and send again."

local function without_sqlite(check)
  local path = nvim.env.PATH
  MiniTest.finally(function()
    nvim.env.PATH = path
  end)
  nvim.env.PATH = nvim.fn.tempname()
  MiniTest.expect.equality(nvim.fn.executable("sqlite3"), 0)
  check()
  nvim.env.PATH = path
end

T["missing sqlite3 names the program and keeps the draft for an explicit Send"] = function()
  local api, session = fixture(nil, nil, "echo")
  local chat = assert(Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local errors, sent, replies = {}, {}, {}
  chat.notify_error = function(message)
    errors[#errors + 1] = message
  end
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      sent[#sent + 1] = event.data.prompt
    elseif event.type == "chunk" then
      replies[#replies + 1] = event.data.content.text
    end
  end)
  assert(chat:attach(session))
  assert(chat:queue_context({ label = "snippet", text = "sample context" }))
  local view = chat.views[session:inspect().id]
  without_sqlite(function()
    for attempt = 1, 2 do
      assert(chat:submit(attempt == 1 and "check this" or nil))
      wait_for(function()
        return #errors == attempt
      end)
      MiniTest.expect.equality(errors[attempt], MISSING_SQLITE)
      MiniTest.expect.equality(view.renderer:prompt_text(), "[context: snippet] check this")
      local queue = session:queue_inspect()
      MiniTest.expect.equality({ queue.revision, queue.uncertain, queue.entries }, { 0, false, {} })
      MiniTest.expect.equality(queue.uncertain_proposal, nil)
    end
  end)
  MiniTest.expect.equality(sent, {})
  assert(chat:submit())
  wait_for(function()
    local queue = session:queue_inspect()
    return #sent > 0 and not queue.pending and queue.active == nil
  end)
  MiniTest.expect.equality(
    sent,
    { { { type = "text", text = "sample context" }, { type = "text", text = "check this" } } }
  )
  MiniTest.expect.equality(replies, { "sample context" })
  MiniTest.expect.equality(view.renderer:prompt_text(), "")
end

T["missing sqlite3 on a later Send preserves active and waiting work"] = function()
  local _, session = fixture(nil, nil, "hold")
  assert(admit(session, "active"))
  wait_for(function()
    return session:queue_inspect().active_status == "dispatched"
  end)
  assert(admit(session, "waiting"))
  local before = session:queue_inspect()
  without_sqlite(function()
    local id, err = admit(session, "new")
    MiniTest.expect.equality({ id, err }, { nil, MISSING_SQLITE })
    MiniTest.expect.equality(session:queue_inspect(), before)
  end)
end

local function interrupted_save(after_repair)
  local directory = nvim.fn.tempname()
  local _, session = fixture(directory, nil, "echo")
  if after_repair then
    without_sqlite(function()
      local id, err = admit(session, "keep this")
      MiniTest.expect.equality({ id, err }, { nil, MISSING_SQLITE })
    end)
  end
  -- Commit the real write, then lose the acknowledgement. A signal can
  -- accompany exit code zero in vim.system's result.
  local path = nvim.env.PATH
  MiniTest.finally(function()
    nvim.env.PATH = path
  end)
  nvim.fn.mkdir(directory, "p", 448)
  local wrapper = directory .. "/sqlite3"
  assert(nvim.fn.writefile({
    "#!/bin/sh",
    nvim.fn.shellescape(nvim.fn.exepath("sqlite3")) .. ' "$@" || exit 1',
    "kill -TERM $$",
  }, wrapper) == 0)
  assert(nvim.uv.fs_chmod(wrapper, 448))
  nvim.env.PATH = directory
  local id, err = admit(session, "keep this")
  nvim.env.PATH = path
  MiniTest.expect.equality({ id, err }, { nil, "queue storage outcome is uncertain; review before retrying" })
  local saved = nvim
    .system({ "sqlite3", "-readonly", session.owner.queue_store.path, "SELECT revision FROM queues;" }, { text = true })
    :wait()
  MiniTest.expect.equality({ saved.code, saved.stdout }, { 0, "1\n" })
  local queue = session:queue_inspect()
  MiniTest.expect.equality(queue.uncertain, true)
  MiniTest.expect.equality(queue.uncertain_proposal.entries[1].display_text, "keep this")
  MiniTest.expect.equality(session:queue_continue(queue.revision, function() end), false)
  MiniTest.expect.equality(session:enqueue("again", function() end), false)
  MiniTest.expect.equality(session:inspect().current_turn, 0)
end

T["a signalled sqlite3 write cannot authorize dispatch"] = function()
  interrupted_save(false)
end

T["a lost write reply after restoring sqlite3 still blocks replay"] = function()
  interrupted_save(true)
end

T["an unacknowledged queue write stays uncertain and cannot be replayed"] = function()
  local api, session = fixture()
  session.owner.queue_store.save = function(_, _, _, _, callback)
    nvim.schedule(function()
      callback("queue storage outcome is uncertain; review before retrying")
    end)
  end
  local chat = assert(Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(chat:submit("unknown admission"))
  wait_for(function()
    return session:queue_inspect().uncertain
  end)
  local state = session:queue_inspect()
  MiniTest.expect.equality(#state.entries, 0)
  MiniTest.expect.equality(state.uncertain_proposal.entries[1].display_text, "unknown admission")
  MiniTest.expect.equality(chat.views[session:inspect().id].renderer:prompt_text(), "unknown admission")
  MiniTest.expect.equality(session:inspect().current_turn, 0)
  local started = session:enqueue("unknown admission", function() end)
  MiniTest.expect.equality(started, false)
end

local function resume(api, original)
  local resumed = assert(api:load_session("mock", original:inspect().acp_session_id, { cwd = nvim.fn.getcwd() }))
  wait_for(function()
    return resumed:inspect().status == "ready"
  end)
  return resumed
end

T["transport loss preserves uncertain dispatched work and pauses later entries"] = function()
  local api, session = fixture(nil, nil, "crash")
  local first, second
  assert(session:enqueue("may have arrived", function(id, err)
    first = assert(id, err)
  end))
  assert(session:enqueue("must wait", function(id, err)
    second = assert(id, err)
  end))
  wait_for(function()
    return first ~= nil and second ~= nil
  end)
  wait_for(function()
    local queue = session:queue_inspect()
    return session:inspect().status == "error" and queue.uncertain
  end)
  local queue = session:queue_inspect()
  MiniTest.expect.equality(queue.active.id, first)
  MiniTest.expect.equality(queue.active_status, "uncertain")
  MiniTest.expect.equality(queue.entries[1].id, second)
  MiniTest.expect.equality(queue.paused, true)
  MiniTest.expect.equality(session:inspect().queue_blocker, "uncertain")
  needs_owner_identity()
  local restored = resume(api, session)
  local review = restored:queue_inspect()
  MiniTest.expect.equality(review.recovery_review, true)
  assert(change(function(callback)
    return restored:queue_resolve_active(first, review.revision, "drop", callback)
  end))
  MiniTest.expect.equality(restored:queue_inspect().entries[1].id, second)
  MiniTest.expect.equality(restored:queue_inspect().paused, true)
  MiniTest.expect.equality(restored:inspect().current_turn, 0)
end

for _, choice in ipairs({ "drop", "resend" }) do
  T["Resume after Agent crash blocks Send until explicit " .. choice] = function()
    needs_owner_identity()
    local api, session = fixture(nil, nil, "crash")
    local entry = assert(admit(session, "example"))
    local function after_crash(original)
      wait_for(function()
        local queue = original:queue_inspect()
        return original:inspect().status == "error" and queue.uncertain and not queue.pending
      end)
      return resume(api, original)
    end
    local restored = after_crash(session)
    local chat = assert(Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false }))
    MiniTest.finally(function()
      chat:dispose()
    end)
    assert(chat:attach(restored))
    local view = chat.views[restored:inspect().id]
    local function header()
      return nvim.api.nvim_buf_get_lines(view.renderer.buffer, 1, 2, false)[1]
    end
    assert(header():find("Send blocked · Outcome unknown · :LouiselmQueue", 1, true), header())
    local review = restored:queue_inspect()
    local sent, reason = chat:submit("draft")
    MiniTest.expect.equality(
      { sent, reason },
      { nil, "Review the interrupted instruction in :LouiselmQueue before sending." }
    )
    MiniTest.expect.equality(view.renderer:prompt_text(), "draft")
    MiniTest.expect.equality(restored:inspect().current_turn, 0)
    assert(change(function(callback)
      return restored:queue_resolve_active(entry, review.revision, choice, callback)
    end))
    if choice == "drop" then
      wait_for(function()
        return header():find("Your turn", 1, true) ~= nil
      end)
      MiniTest.expect.equality(restored:inspect().current_turn, 0)
      MiniTest.expect.equality(view.renderer:prompt_text(), "draft")
      assert(chat:submit())
    end
    -- This mock crashes on every prompt. Neither the new draft nor an
    -- explicit resend may trigger another retry on the next Resume.
    local reopened = after_crash(restored)
    MiniTest.expect.equality(restored:inspect().current_turn, 1)
    MiniTest.expect.equality(reopened:inspect().current_turn, 0)
    MiniTest.expect.equality(reopened:queue_inspect().recovery_review, true)
    MiniTest.expect.equality(reopened:queue_inspect().active.display_text, choice == "drop" and "draft" or "example")
  end
end

T["a failed transport write remains uncertain when admission reports uncertainty"] = function()
  local api, session = fixture()
  local transport = session.client.transport
  local send = transport.send
  transport.send = function(self, message)
    if message.method == "session/prompt" then
      return false, "synthetic transport failure"
    end
    return send(self, message)
  end
  assert(admit(session, "delivery cannot be inferred"))
  wait_for(function()
    local queue = session:queue_inspect()
    return session:inspect().status == "error"
      and queue.paused
      and (queue.uncertain or queue.active_status == "not_sent")
  end)
  local queue = session:queue_inspect()
  MiniTest.expect.equality(queue.active_status, "uncertain")
  MiniTest.expect.equality(queue.uncertain, true)
  MiniTest.expect.equality(session:queue_continue(queue.revision, function() end), false)
  local flushed
  api:flush_recording(function(err)
    assert(err == nil)
    flushed = true
  end)
  wait_for(function()
    return flushed and not session:queue_inspect().pending
  end)
  local restored = assert(api:load_session("mock", session:inspect().acp_session_id, { cwd = nvim.fn.getcwd() }))
  wait_for(function()
    return restored:inspect().status == "ready"
  end)
  local saved = restored:queue_inspect()
  MiniTest.expect.equality(saved.active_status, "uncertain")
  MiniTest.expect.equality(restored:queue_continue(saved.revision, function() end), false)
end

T["Session Disposal completes only after its saved waiting work is fenced"] = function()
  local _, session = fixture()
  local permission
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)
  assert(session:prompt("active"))
  wait_for(function()
    return permission ~= nil
  end)
  assert(admit(session, "waiting at disposal"))
  local store = session.owner.queue_store
  local save = store.save
  local release
  store.save = function(self, id, revision, snapshot, callback)
    if snapshot.state.disposed then
      release = function()
        save(self, id, revision, snapshot, callback)
      end
    else
      save(self, id, revision, snapshot, callback)
    end
  end
  local finished, failure
  assert(session:dispose(nil, function(ok, err)
    finished, failure = ok, err
  end))
  wait_for(function()
    return release ~= nil
  end)
  MiniTest.expect.equality(finished, nil)
  MiniTest.expect.equality(session:inspect().status, "disposing")
  MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "waiting at disposal")
  MiniTest.expect.equality({ session:prompt("late") }, { nil, "session is not ready" })
  release()
  wait_for(function()
    return finished ~= nil
  end)
  MiniTest.expect.equality({ finished, failure }, { true })
  MiniTest.expect.equality(session:inspect().status, "disposed")
  MiniTest.expect.equality(session:queue_inspect().disposed, true)
  MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "waiting at disposal")
end

for _, outcome in ipairs({ "absent", "hardlinked", "unlinked again" }) do
  T["Disposal rechecks an unlinked rollback journal once: " .. outcome] = function()
    local _, session = fixture()
    -- Other consumers can inspect the same database through the API store.
    -- Only this queue's save should observe the simulated unlink.
    local store = require("louiselm.session.queue_store").new(session.owner.queue_store.directory)
    session.queue = assert(require("louiselm.session.queue").new(session, store))
    session.queue:pause("review")
    assert(admit(session, "waiting"))
    local revision = session:queue_inspect().revision

    -- Linux lstat can finish on the inode SQLite just unlinked. Return that
    -- metadata asynchronously while the pathname reflects the next lookup.
    local journal = store.path .. "-journal"
    local fd = assert(nvim.uv.fs_open(journal, "wx", 384))
    MiniTest.finally(function()
      assert(nvim.uv.fs_close(fd))
    end)
    assert(nvim.uv.fs_unlink(journal))
    assert(nvim.uv.fs_fstat(fd).nlink == 0)
    if outcome == "hardlinked" then
      assert(nvim.uv.fs_close(assert(nvim.uv.fs_open(journal, "wx", 384))))
      assert(nvim.uv.fs_link(journal, journal .. ".link"))
    end
    local probes = 0
    store.lstat_sidecar = function(path, callback)
      if path == journal then
        probes = probes + 1
        if probes == 1 or (probes == 2 and outcome == "unlinked again") then
          return nvim.uv.fs_fstat(fd, callback)
        end
      end
      return nvim.uv.fs_lstat(path, callback)
    end
    local calls, disposed, failure = 0, nil, nil
    assert(session:dispose(nil, function(ok, err)
      assert(not nvim.in_fast_event())
      calls, disposed, failure = calls + 1, ok, err
    end))
    MiniTest.expect.equality(calls, 0)
    wait_for(function()
      return calls > 0
    end)
    local accepted = outcome == "absent"
    if accepted then
      assert(disposed, failure)
    else
      MiniTest.expect.equality(
        { disposed, failure },
        { false, "queue storage requires an owned private directory and file" }
      )
      assert(session:abandon())
    end
    local query = nvim
      .system({
        "sqlite3",
        "-readonly",
        "-init",
        "/dev/null",
        store.path,
        "SELECT revision,coalesce(json_extract(payload,'$.state.disposed'),0) FROM queues;",
      }, { text = true })
      :wait()
    assert(query.code == 0, query.stderr)
    MiniTest.expect.equality(query.stdout, accepted and (revision + 1) .. "|1\n" or revision .. "|0\n")
    MiniTest.expect.equality({ probes, calls }, { 2, 1 })
  end
end

T["a failed Disposal fence is reported and never claims the queue was disposed"] = function()
  local _, session = fixture()
  local permission
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)
  assert(session:prompt("active"))
  wait_for(function()
    return permission ~= nil
  end)
  assert(admit(session, "waiting"))
  local store = session.owner.queue_store
  local save = store.save
  store.save = function(self, id, revision, snapshot, callback)
    if snapshot.state.disposed then
      nvim.schedule(function()
        callback("synthetic uncertain fence")
      end)
    else
      save(self, id, revision, snapshot, callback)
    end
  end
  local done, disposed, failure
  assert(session:dispose(nil, function(ok, err)
    done, disposed, failure = true, ok, err
  end))
  wait_for(function()
    return done
  end)
  MiniTest.expect.equality({ disposed, failure }, { false, "synthetic uncertain fence" })
  MiniTest.expect.equality(session:inspect().status, "error")
  MiniTest.expect.equality(session:queue_inspect().uncertain, true)
  MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "waiting")
  assert(session:abandon())
end

T["Disposal during an unacknowledged admission preserves its uncertain payload"] = function()
  local api, session = fixture()
  local release
  session.owner.queue_store.save = function(_, _, _, _, callback)
    release = function()
      callback("admission acknowledgement lost")
    end
  end
  local chat = assert(Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(chat:submit("possibly accepted"))
  wait_for(function()
    return release ~= nil
  end)
  local disposed, failure
  assert(session:dispose(nil, function(ok, err)
    disposed, failure = ok, err
  end))
  release()
  wait_for(function()
    return disposed ~= nil
  end)
  MiniTest.expect.equality({ disposed, failure }, { false, "admission acknowledgement lost" })
  local queue = session:queue_inspect()
  MiniTest.expect.equality(queue.uncertain, true)
  MiniTest.expect.equality(queue.uncertain_proposal.entries[1].display_text, "possibly accepted")
  assert(session:abandon())
end

T["registry Disposal acknowledges only after all Session queue fences finish"] = function()
  local release, released
  MiniTest.finally(function()
    if release ~= nil and not released then
      release()
    end
  end)
  local api, session = fixture()
  local permission
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)
  assert(session:prompt("active"))
  wait_for(function()
    return permission ~= nil
  end)
  assert(admit(session, "waiting"))
  local store = session.owner.queue_store
  local save = store.save
  store.save = function(self, id, revision, snapshot, callback)
    if snapshot.state.disposed then
      release = function()
        released = true
        save(self, id, revision, snapshot, callback)
      end
    else
      save(self, id, revision, snapshot, callback)
    end
  end
  local result
  assert(api:dispose(function(ok, err)
    result = { ok, err }
  end))
  wait_for(function()
    return release ~= nil
  end)
  MiniTest.expect.equality(result, nil)
  MiniTest.expect.equality(session:inspect().status, "disposing")
  release()
  wait_for(function()
    return result ~= nil
  end)
  MiniTest.expect.equality(result, { true })
  MiniTest.expect.equality(session:inspect().status, "disposed")
end

T["process-wide Disposal waits for queue fences before acknowledging completion"] = function()
  local release, released
  MiniTest.finally(function()
    if release ~= nil and not released then
      release()
    end
  end)
  local _, session = fixture()
  local permission
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)
  assert(session:prompt("active"))
  wait_for(function()
    return permission ~= nil
  end)
  assert(admit(session, "waiting"))
  local store = session.owner.queue_store
  local save = store.save
  store.save = function(self, id, revision, snapshot, callback)
    if snapshot.state.disposed then
      release = function()
        released = true
        save(self, id, revision, snapshot, callback)
      end
    else
      save(self, id, revision, snapshot, callback)
    end
  end
  local result
  assert(Session.dispose_all(function(ok, err)
    result = { ok, err }
  end))
  wait_for(function()
    return release ~= nil
  end)
  MiniTest.expect.equality(result, nil)
  release()
  wait_for(function()
    return result ~= nil
  end)
  MiniTest.expect.equality(result, { true })
end

T["editor abandonment preserves saved waiting work instead of fencing it as disposed"] = function()
  local _, session = fixture()
  local permission
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)
  assert(session:prompt("active"))
  wait_for(function()
    return permission ~= nil
  end)
  assert(admit(session, "review after editor exit"))
  local database = session.owner.queue_store.path
  assert(session:abandon())
  local query = nvim
    .system({
      "sqlite3",
      "-json",
      database,
      "SELECT COALESCE(json_extract(payload,'$.state.disposed'),0) AS disposed FROM queues;",
    }, { text = true })
    :wait()
  assert(query.code == 0, query.stderr)
  MiniTest.expect.equality(nvim.json.decode(query.stdout)[1].disposed, 0)
end

T["waiting work is bounded, editable by revision, and Stop pauses until Continue"] = function()
  local _, session = fixture()
  local permissions, dispatched = {}, {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    elseif event.type == "prompt_dispatched" then
      dispatched[#dispatched + 1] = event.data
    end
  end)
  assert(session:prompt("active"))
  wait_for(function()
    return #permissions == 1
  end)
  local ids = {}
  for index = 1, 20 do
    ids[index] = assert(admit(session, "waiting " .. index))
  end
  local returned, rejected
  assert(session:enqueue("one too many", function(id, err)
    assert(returned, "queue-full callback ran before enqueue returned")
    rejected = { id, err }
  end))
  returned = true
  wait_for(function()
    return rejected ~= nil
  end)
  MiniTest.expect.equality(rejected[1], nil)
  MiniTest.expect.equality(rejected[2], "Session queue is full (20 waiting instructions)")
  local initial = session:queue_inspect()
  MiniTest.expect.equality(#initial.entries, 20)
  assert(change(function(callback)
    return session:queue_move(ids[20], 1, initial.revision, callback)
  end))
  returned, rejected = false, nil
  assert(session:queue_cancel(ids[1], initial.revision, function(changed, err)
    assert(returned, "stale-revision callback ran before queue_cancel returned")
    rejected = { changed, err }
  end))
  returned = true
  wait_for(function()
    return rejected ~= nil
  end)
  MiniTest.expect.equality(rejected, { false, "queue changed; review it again" })
  local reordered = session:queue_inspect()
  MiniTest.expect.equality(reordered.entries[1].id, ids[20])
  assert(change(function(callback)
    return session:queue_replace(ids[20], reordered.revision, "replacement", callback)
  end))
  local replaced = session:queue_inspect()
  MiniTest.expect.equality(replaced.entries[1].display_text, "replacement")
  assert(replaced.entries[1].id ~= ids[20])
  MiniTest.expect.equality(replaced.entries[2].id, ids[1])
  assert(change(function(callback)
    return session:queue_cancel(ids[1], replaced.revision, callback)
  end))
  assert(session:cancel())
  wait_for(function()
    return session:inspect().status == "ready" and session:queue_inspect().paused
  end)
  assert(admit(session, "added while paused"))
  nvim.wait(100)
  MiniTest.expect.equality(#dispatched, 1)
  local paused = session:queue_inspect()
  MiniTest.expect.equality(#paused.entries, 20)
  assert(change(function(callback)
    return session:queue_continue(paused.revision, callback)
  end))
  wait_for(function()
    return #dispatched == 2 and #permissions == 2
  end)
  MiniTest.expect.equality(dispatched[2].display_text, "replacement")
end

T["a full queue refuses Chat Send and preserves the private draft"] = function()
  local api, session = fixture()
  local permission
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)
  assert(session:prompt("active"))
  wait_for(function()
    return permission ~= nil
  end)
  for index = 1, 20 do
    assert(admit(session, "waiting " .. index))
  end
  local chat = assert(Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false }))
  local notify, notifications = nvim.notify, {}
  rawset(nvim, "notify", function(message)
    notifications[#notifications + 1] = message
  end)
  MiniTest.finally(function()
    rawset(nvim, "notify", notify)
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(chat:queue_context({ label = "file", text = "private context" }))
  assert(chat:submit("keep this draft"))
  wait_for(function()
    return #notifications > 0
  end)
  local view = chat.views[session:inspect().id]
  MiniTest.expect.equality(view.renderer:prompt_text(), "[context: file] keep this draft")
  MiniTest.expect.equality(view.draft.contexts, { { label = "file", text = "private context" } })
  MiniTest.expect.equality(#session:queue_inspect().entries, 20)
  MiniTest.expect.equality(notifications[1]:find("queue is full", 1, true) ~= nil, true)
end

-- louiselm-wfae7 observed a refusal and a cancelled turn, without a wire
-- capture. The mock orders the cancellation after the operator's reply.
local function refuse_edit(when)
  local _, session = fixture(nil, nil, "permission_cancel")
  local permissions, dispatched, order = {}, {}, {}
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched[#dispatched + 1] = event.data.display_text
    elseif event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    elseif event.type == "permission_resolved" then
      order[#order + 1] = event.type
    elseif event.type == "turn_done" then
      order[#order + 1] = event.data.stopReason
      if when == "during" then
        assert(session:enqueue("waiting", function(id, err)
          assert(id, err)
        end))
      end
    end
  end)
  assert(admit(session, "first edit"))
  wait_for(function()
    return #permissions == 1
  end)
  if when == "before" then
    assert(admit(session, "waiting"))
  end
  assert(permissions[1].respond({ outcome = { outcome = "selected", optionId = "reject" } }))
  wait_for(function()
    local queue = session:queue_inspect()
    return #order == 2 and not queue.pending and queue.active == nil
  end)
  MiniTest.expect.equality(order, { "permission_resolved", "cancelled" })
  MiniTest.expect.equality(session:queue_inspect().stop, nil)
  MiniTest.expect.equality(dispatched, { "first edit" })
  return session, permissions, dispatched
end

T["a refused edit followed by Agent cancellation lets one fresh Send through"] = function()
  local session, permissions, dispatched = refuse_edit()
  local settled = session:queue_inspect()
  assert(admit(session, "second edit"))
  wait_for(function()
    local queue = session:queue_inspect()
    return #permissions == 2 or (queue.paused and not queue.pending)
  end)
  MiniTest.expect.equality(#session:queue_inspect().entries, 0)
  MiniTest.expect.equality({ settled.paused, settled.uncertain, settled.reason }, { false, false })
  MiniTest.expect.equality(dispatched, { "first edit", "second edit" })
  MiniTest.expect.equality(#permissions, 2)
end

for _, when in ipairs({ "before", "during" }) do
  T["Send " .. when .. " Agent cancellation waits for Continue after a refused edit"] = function()
    local session, permissions, dispatched = refuse_edit(when)
    local queue = session:queue_inspect()
    MiniTest.expect.equality(queue.paused, true)
    MiniTest.expect.equality(queue.entries[1].display_text, "waiting")
    assert(change(function(callback)
      return session:queue_continue(queue.revision, callback)
    end))
    wait_for(function()
      return #permissions == 2
    end)
    MiniTest.expect.equality(dispatched, { "first edit", "waiting" })
  end
end

T["a confirmed Stop on an empty queue lets the next Send dispatch"] = function()
  local _, session = fixture(nil, nil, "hold")
  local dispatched = 0
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched = dispatched + 1
    end
  end)
  assert(admit(session, "first"))
  wait_for(function()
    return dispatched == 1
  end)
  assert(session:cancel())
  wait_for(function()
    local queue = session:queue_inspect()
    return queue.stop and queue.stop.status == "acknowledged" and not queue.pending
  end)
  local queue = session:queue_inspect()
  MiniTest.expect.equality(queue.paused, false)
  MiniTest.expect.equality(queue.reason, nil)
  assert(admit(session, "next"))
  wait_for(function()
    return dispatched == 2
  end)
end

T["an instruction added before Stop settles waits for Continue"] = function()
  local _, session = fixture()
  local permissions, dispatched = {}, {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    elseif event.type == "prompt_dispatched" then
      dispatched[#dispatched + 1] = event.data
    end
  end)
  assert(session:prompt("active"))
  wait_for(function()
    return #permissions == 1
  end)
  assert(session:cancel())
  assert(admit(session, "during Stop"))
  wait_for(function()
    return session:inspect().status == "ready" and not session:queue_inspect().pending
  end)
  MiniTest.expect.equality(#dispatched, 1)
  local paused = session:queue_inspect()
  MiniTest.expect.equality(paused.paused, true)
  MiniTest.expect.equality(#paused.entries, 1)
  assert(change(function(callback)
    return session:queue_continue(paused.revision, callback)
  end))
  wait_for(function()
    return #dispatched == 2
  end)
end

T["Stop records its request and the exact peer acknowledgement without dropping waiting work"] = function()
  local _, session = fixture(nil, nil, "hold")
  local dispatched
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched = true
    end
  end)
  local target = assert(session:prompt("active"))
  wait_for(function()
    return dispatched
  end)
  assert(admit(session, "waiting"))
  local client = assert(session.client)
  local original, held = client.cancel, nil
  client.cancel = function(_, params)
    held = params
    return true
  end
  MiniTest.finally(function()
    client.cancel = original
  end)
  assert(session:stop(target))
  wait_for(function()
    local stop = session:queue_inspect().stop
    return held ~= nil and stop ~= nil and stop.status == "requested"
  end)
  local pending = session:queue_inspect()
  MiniTest.expect.equality(pending.stop.target_turn_id, target)
  MiniTest.expect.equality(pending.paused, true)
  MiniTest.expect.equality(pending.entries[1].display_text, "waiting")
  local continued, reason = change(function(callback)
    return session:queue_continue(pending.revision, callback)
  end)
  MiniTest.expect.equality({ continued, reason }, { false, "cancellation outcome requires reconciliation" })
  client.cancel = original
  assert(original(client, assert(held)))
  wait_for(function()
    local stop = session:queue_inspect().stop
    return stop ~= nil and stop.status == "acknowledged"
  end)
  MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "waiting")
end

T["Stop pauses an idle Session while a queued dispatch is committing"] = function()
  local release, released
  MiniTest.finally(function()
    if release ~= nil and not released then
      release()
    end
  end)
  local _, session = fixture(nil, nil, "echo")
  local store = session.owner.queue_store
  local save = store.save
  store.save = function(self, id, revision, snapshot, callback)
    if snapshot.state.active_status == "admitting" and release == nil then
      release = function()
        released = true
        save(self, id, revision, snapshot, callback)
      end
    else
      save(self, id, revision, snapshot, callback)
    end
  end
  assert(admit(session, "must stay paused"))
  wait_for(function()
    return release ~= nil
  end)
  MiniTest.expect.equality(session:inspect().status, "ready")
  assert(session:cancel())
  release()
  wait_for(function()
    local queue = session:queue_inspect()
    return queue.paused and not queue.pending
  end)
  MiniTest.expect.equality(session:inspect().current_turn, 0)
  MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "must stay paused")
end

T["a crashed editor recovers its waiting payload paused without replaying an uncertain turn"] = function()
  local directory = nvim.fn.tempname()
  local acp_id = crash_editor(directory, false)
  local _, restored = fixture(directory, acp_id)
  local recovered = restored:queue_inspect()
  assert(#recovered.entries == 1, nvim.inspect(recovered))
  MiniTest.expect.equality(recovered.paused, true)
  MiniTest.expect.equality(recovered.uncertain, true)
  MiniTest.expect.equality(#recovered.entries, 1)
  MiniTest.expect.equality(recovered.entries[1].display_text, "saved for review")
  local resumed = restored:queue_continue(recovered.revision, function() end)
  MiniTest.expect.equality(resumed, false)
  nvim.wait(100)
  MiniTest.expect.equality(restored:inspect().current_turn, 0)
end

-- louiselm-24fm9: dispatch was durable when power failed. Only the previous
-- boot identity is simulated. The killed editor never ran its exit handler.
local function power_loss(directory)
  local acp_id = crash_editor(directory, false, false, "power_loss")
  local result = nvim
    .system({
      "sqlite3",
      directory .. "/queues/queues.sqlite3",
      "UPDATE queues SET payload=json_set(payload,'$.owner.boot','00000000-0000-0000-0000-000000000000');",
    }, { text = true })
    :wait()
  assert(result.code == 0, result.stderr)
  return acp_id
end

T["a reboot during dispatch permits review, then a fresh Send without replay"] = function()
  needs_owner_identity()
  local directory = nvim.fn.tempname()
  local acp_id = power_loss(directory)
  local api, restored = fixture(directory, acp_id, "echo")
  local function reload()
    assert(restored:abandon())
    restored = assert(api:load_session("mock", acp_id, { cwd = nvim.fn.getcwd() }))
    wait_for(function()
      return restored:inspect().status == "ready"
    end)
  end
  local queue = restored:queue_inspect()
  MiniTest.expect.equality(queue.recovery_review, true)
  MiniTest.expect.equality(restored:inspect().current_turn, 0)
  MiniTest.expect.equality(restored:enqueue("premature", function() end), false)
  reload()
  local review = restored:queue_inspect()
  MiniTest.expect.equality(review.recovery_review, true)
  MiniTest.expect.equality(review.active_turn_id, queue.active_turn_id)
  local chat = assert(Chat.new(api))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(restored))
  local submitted, err = chat:submit("continue")
  MiniTest.expect.equality(submitted, nil)
  MiniTest.expect.equality(err, "Review the interrupted instruction in :LouiselmQueue before sending.")
  MiniTest.expect.equality(chat.views[restored:inspect().id].renderer:prompt_text(), "continue")
  chat:dispose()
  assert(change(function(callback)
    return restored:queue_resolve_active(review.active.id, review.revision, "drop", callback)
  end))
  reload()
  MiniTest.expect.equality(restored:queue_inspect().uncertain, false)
  MiniTest.expect.equality(restored:inspect().current_turn, 0)
  assert(admit(restored, "continue"))
  wait_for(function()
    return restored:inspect().current_turn == 1 and restored:inspect().status == "ready"
  end)
end

-- The 2026-12-08 report for ACP 01a254bf-7311-7513-b854-da249e379277
-- recorded dispatch, then Disposal with peer_response=false. No payload from
-- the live Session is used here.
for _, choice in ipairs({ "drop", "resend" }) do
  T["operator can " .. choice .. " a disposed active instruction after restart"] = function()
    needs_owner_identity()
    local directory = nvim.fn.tempname()
    local acp_id = crash_editor(directory, false, false, "disposed_active")
    local api, restored = fixture(directory, acp_id, "hold")
    local queue = restored:queue_inspect()
    MiniTest.expect.equality(queue.active.display_text, "interrupted instruction")
    MiniTest.expect.equality(queue.recovery_review, true)
    MiniTest.expect.equality(restored:inspect().current_turn, 0)
    nvim.wait(100)
    MiniTest.expect.equality(restored:inspect().current_turn, 0)
    local stale, stale_error = change(function(callback)
      return restored:queue_resolve_active(queue.active.id, queue.revision - 1, choice, callback)
    end)
    MiniTest.expect.equality({ stale, stale_error }, { false, "queue changed; review it again" })
    local chat = assert(Chat.new(api))
    local previous_select = nvim.ui.select
    MiniTest.finally(function()
      nvim.ui.select = previous_select
      chat:dispose()
    end)
    assert(chat:attach(restored))
    local selections = 0
    nvim.ui.select = function(items, _, callback)
      selections = selections + 1
      if selections == 1 then
        MiniTest.expect.equality(#items, 1)
        MiniTest.expect.equality(items[1].entry.display_text, "interrupted instruction")
        callback(items[1])
      else
        MiniTest.expect.equality(items, { "Inspect", "Settled, drop it", "Resend once" })
        callback(choice == "drop" and items[2] or items[3])
      end
    end
    assert(chat:manage_queue())
    wait_for(function()
      return not restored:queue_inspect().recovery_review
    end)
    MiniTest.expect.equality(selections, 2)
    nvim.ui.select = previous_select
    chat:dispose()
    if choice == "resend" then
      wait_for(function()
        return restored:inspect().current_turn == 1
      end)
    else
      MiniTest.expect.equality(restored:inspect().current_turn, 0)
      MiniTest.expect.equality(restored:queue_inspect().active, nil)
      MiniTest.expect.equality(restored:queue_inspect().paused, false)
    end
    local result = nvim
      .system({
        "sqlite3",
        "-json",
        restored.owner.queue_store.path,
        "SELECT entry_id, turn_id, choice FROM queue_decisions ORDER BY rowid;",
      }, { text = true })
      :wait()
    assert(result.code == 0, result.stderr)
    MiniTest.expect.equality(nvim.json.decode(result.stdout), {
      { entry_id = queue.active.id, turn_id = queue.active_turn_id, choice = choice },
    })
    assert(restored:abandon())
    local flushed
    api:flush_recording(function(err)
      assert(err == nil)
      flushed = true
    end)
    wait_for(function()
      return flushed
    end)
    local _, reloaded = fixture(directory, acp_id, "hold")
    nvim.wait(100)
    MiniTest.expect.equality(reloaded:inspect().current_turn, 0)
    -- Same-editor reload proves the abandoned owner gone (louiselm-ya8jy). A
    -- settled drop fences normally; a resend still in flight needs review.
    -- Settle either before the first fixture deletes the store.
    if choice == "resend" then
      MiniTest.expect.equality(reloaded:queue_inspect().uncertain, true)
      assert(reloaded:abandon())
      return
    end
    local disposed, disposal_error
    assert(reloaded:dispose(nil, function(ok, err)
      disposed, disposal_error = ok, err
    end))
    wait_for(function()
      return disposed ~= nil
    end)
    MiniTest.expect.equality({ disposed, disposal_error }, { true, nil })
  end
end

T["a lost decision acknowledgement never authorizes or retries a resend"] = function()
  needs_owner_identity()
  local directory = nvim.fn.tempname()
  local acp_id = crash_editor(directory, false, false, "disposed_active")
  local api, restored = fixture(directory, acp_id, "hold")
  local queue = restored:queue_inspect()
  assert(queue.recovery_review)
  local store, save = restored.owner.queue_store, restored.owner.queue_store.save
  store.save = function(self, id, revision, snapshot, callback)
    if snapshot.operator_decision then
      save(self, id, revision, snapshot, function(err)
        assert(err == nil, err)
        callback("decision acknowledgement lost")
      end)
    else
      save(self, id, revision, snapshot, callback)
    end
  end
  MiniTest.finally(function()
    store.save = save
  end)
  local changed, err = change(function(callback)
    return restored:queue_resolve_active(queue.active.id, queue.revision, "resend", callback)
  end)
  MiniTest.expect.equality({ changed, err }, { false, "decision acknowledgement lost" })
  MiniTest.expect.equality(restored:queue_inspect().recovery_review, nil)
  MiniTest.expect.equality(restored:inspect().current_turn, 0)
  local retry, retry_error = restored:queue_resolve_active(queue.active.id, queue.revision, "resend", function() end)
  MiniTest.expect.equality({ retry, retry_error }, { false, "decision acknowledgement lost" })
  nvim.wait(100)
  MiniTest.expect.equality(restored:inspect().current_turn, 0)
  assert(restored:abandon())
  local reloaded = assert(api:load_session("mock", acp_id, { cwd = nvim.fn.getcwd() }))
  wait_for(function()
    return reloaded:inspect().status == "ready"
  end)
  local saved = reloaded:queue_inspect()
  MiniTest.expect.equality(saved.active.id, queue.active.id)
  local continued, reason = change(function(callback)
    return reloaded:queue_continue(saved.revision, callback)
  end)
  MiniTest.expect.equality({ continued, reason }, { false, "active queue entry has not settled" })
  MiniTest.expect.equality(reloaded:inspect().current_turn, 0)
end

T["restart preserves an unacknowledged Stop as unknown and keeps waiting work paused"] = function()
  local directory = nvim.fn.tempname()
  local acp_id = crash_editor(directory, false, false, "plain_stop")
  local _, restored = fixture(directory, acp_id)
  local queue = restored:queue_inspect()
  MiniTest.expect.equality(queue.paused, true)
  MiniTest.expect.equality(queue.uncertain, true)
  MiniTest.expect.equality(queue.stop.status, "unknown")
  MiniTest.expect.equality(queue.entries[1].display_text, "saved for review")
  MiniTest.expect.equality(restored:queue_continue(queue.revision, function() end), false)
  MiniTest.expect.equality(restored:inspect().current_turn, 0)
end

T["a fenced former owner and settled turn permit explicit continuation after restart"] = function()
  needs_owner_identity()
  local directory = nvim.fn.tempname()
  local acp_id = crash_editor(directory, true)
  local _, restored = fixture(directory, acp_id)
  local queue = restored:queue_inspect()
  MiniTest.expect.equality(queue.paused, true)
  MiniTest.expect.equality(queue.uncertain, false)
  MiniTest.expect.equality(queue.entries[1].display_text, "saved for review")
  MiniTest.expect.equality(restored:inspect().current_turn, 0)
  assert(change(function(callback)
    return restored:queue_continue(queue.revision, callback)
  end))
  wait_for(function()
    return restored:inspect().current_turn == 1
  end)
end

-- louiselm-pdwh1: an emptied queue saved by editor exit must not
-- hold the first Send after resume behind a Continue with nothing to review.
T["an empty saved queue does not hold the first Send after resume"] = function()
  needs_owner_identity()
  local directory = nvim.fn.tempname()
  local acp_id = crash_editor(directory, false, true, "drained")
  local _, restored = fixture(directory, acp_id, "echo")
  local queue = restored:queue_inspect()
  MiniTest.expect.equality({ queue.paused, queue.uncertain, #queue.entries }, { false, false, 0 })
  assert(admit(restored, "after resume"))
  wait_for(function()
    return restored:inspect().current_turn == 1
  end)
end

T["background activity in an exited editor does not strand a settled empty queue"] = function()
  needs_owner_identity()
  local directory = nvim.fn.tempname()
  local acp_id = crash_editor(directory, false, true, "background")
  local _, restored = fixture(directory, acp_id, "echo")
  local queue = restored:queue_inspect()
  MiniTest.expect.equality(queue.stop.status, "acknowledged")
  MiniTest.expect.equality({ queue.active, #queue.entries, queue.replacement }, { nil, 0, nil })
  MiniTest.expect.equality(queue.reason, nil)
  assert(admit(restored, "after exit"))
  wait_for(function()
    return restored:inspect().current_turn == 1
  end)
end

T["an exited editor's background activity never excuses a missing turn outcome"] = function()
  needs_owner_identity()
  local directory = nvim.fn.tempname()
  local acp_id = crash_editor(directory, false, true, "background")
  local result = nvim
    .system({
      "sqlite3",
      directory .. "/turns.sqlite3",
      "DELETE FROM turn_events WHERE kind='outcome'; SELECT changes();",
    }, { text = true })
    :wait()
  assert(result.code == 0 and result.stdout == "1\n", result.stderr)
  local _, restored = fixture(directory, acp_id, "echo")
  local started, reason = restored:enqueue("blocked", function() end)
  MiniTest.expect.equality({ started, reason }, { false, "saved queue has unresolved turn outcomes" })
  MiniTest.expect.equality(restored:inspect().current_turn, 0)
end

T["Send keeps the draft while the old editor is open and sends it once after exit"] = function()
  needs_owner_identity()
  local directory = nvim.fn.tempname()
  local api, restored, chat, view
  crash_editor(directory, false, true, "overlap", function(acp_id)
    api, restored = fixture(directory, acp_id, "echo")
    chat = assert(Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false }))
    MiniTest.finally(function()
      chat:dispose()
    end)
    assert(chat:attach(restored))
    view = chat.views[restored:inspect().id]
    assert(chat:submit("keep this draft"))
    wait_for(function()
      return not restored:queue_inspect().pending
    end)
    MiniTest.expect.equality(
      restored:queue_inspect().reason,
      "This Session is open in another Neovim. Close it and send again."
    )
    MiniTest.expect.equality(view.renderer:prompt_text(), "keep this draft")
    MiniTest.expect.equality(restored:inspect().current_turn, 0)
  end)
  assert(chat:submit())
  local duplicate, reason = chat:submit()
  MiniTest.expect.equality({ duplicate, reason }, { nil, "Checking the saved queue. Wait for Send to finish." })
  wait_for(function()
    return restored:inspect().current_turn == 1
      and restored:inspect().status == "ready"
      and not restored:queue_inspect().pending
  end)
  MiniTest.expect.equality(view.renderer:prompt_text(), "")
  MiniTest.expect.equality(restored:queue_inspect().entries, {})
end

local function drained_owner()
  needs_owner_identity()
  local api, original = fixture(nil, nil, "echo")
  assert(admit(original, "before"))
  wait_for(function()
    return original:inspect().current_turn == 1
      and original:inspect().status == "ready"
      and original:queue_inspect().active == nil
      and not original:queue_inspect().pending
  end)
  return api, original
end

T["Send reloads work added by the old owner after Resume and keeps it paused"] = function()
  local api, original = drained_owner()
  local resumed = resume(api, original)
  local id, reason = admit(resumed, "while open")
  MiniTest.expect.equality(
    { id, reason },
    { nil, "This Session is already open here. Send from the original Session." }
  )
  original.queue:pause("review")
  assert(admit(original, "late entry"))
  assert(original:abandon())
  assert(admit(resumed, "new entry"))
  local queue = resumed:queue_inspect()
  MiniTest.expect.equality(
    { queue.paused, queue.entries[1].display_text, queue.entries[2].display_text },
    { true, "late entry", "new entry" }
  )
  MiniTest.expect.equality(resumed:inspect().current_turn, 0)
end

T["two waiting Sessions race to take one saved queue and only one dispatches"] = function()
  local api, original = drained_owner()
  local first, second = resume(api, original), resume(api, original)
  assert(original:abandon())
  local store = original.owner.queue_store
  local owner_dead, claims = store.owner_dead, {}
  MiniTest.finally(function()
    store.owner_dead = owner_dead
  end)
  -- Both claimants see the same released revision before either can write.
  store.owner_dead = function(self, owner, callback, id, claimant)
    owner_dead(self, owner, function(dead, live)
      assert(dead)
      claims[#claims + 1] = function()
        callback(dead, live)
      end
    end, id, claimant)
  end
  local accepted, refused = 0, 0
  local function result(id, err)
    if id then
      accepted = accepted + 1
    else
      assert(err == "former queue ownership could not be fenced", err)
      refused = refused + 1
    end
  end
  assert(first:enqueue("first", result))
  assert(second:enqueue("second", result))
  wait_for(function()
    return #claims == 2
  end)
  store.owner_dead = owner_dead
  claims[1]()
  claims[2]()
  wait_for(function()
    return accepted + refused == 2
      and not first:queue_inspect().pending
      and not second:queue_inspect().pending
      and first:inspect().status == "ready"
      and second:inspect().status == "ready"
  end)
  MiniTest.expect.equality(
    { accepted, refused, first:inspect().current_turn + second:inspect().current_turn },
    { 1, 1, 1 }
  )
end

T["a new Resume cannot take an ownership write awaiting its acknowledgement"] = function()
  local api, original = drained_owner()
  local first = resume(api, original)
  assert(original:abandon())
  local store, save = original.owner.queue_store, original.owner.queue_store.save
  local release, accepted
  MiniTest.finally(function()
    store.save = save
  end)
  store.save = function(self, id, revision, snapshot, callback)
    store.save = save
    save(self, id, revision, snapshot, function(err)
      assert(err == nil, err)
      release = callback
    end)
  end
  assert(first:enqueue("first", function(id, err)
    accepted = assert(id, err)
  end))
  wait_for(function()
    return release ~= nil
  end)
  local second = resume(api, first)
  MiniTest.expect.equality(second:queue_inspect().uncertain, true)
  release()
  wait_for(function()
    return accepted ~= nil and first:inspect().current_turn == 1
  end)
  MiniTest.expect.equality(second:inspect().current_turn, 0)
end

T["Disposal cancels Send during the owner check and ignores a late reply"] = function()
  local api, original = drained_owner()
  local resumed = resume(api, original)
  local revision = original:queue_inspect().revision
  assert(original:abandon())
  local store = original.owner.queue_store
  local owner_dead, release = store.owner_dead, nil
  MiniTest.finally(function()
    store.owner_dead = owner_dead
  end)
  store.owner_dead = function(_, _, callback)
    release = callback
  end
  local results = {}
  assert(resumed:enqueue("never sent", function(id, err)
    results[#results + 1] = id or err
  end))
  wait_for(function()
    return release ~= nil
  end)
  local disposed
  assert(resumed:dispose(nil, function(ok)
    disposed = ok
  end))
  wait_for(function()
    return disposed ~= nil
  end)
  assert(release)(true)
  MiniTest.expect.equality(disposed, false)
  MiniTest.expect.equality(results, { "Session Disposal stopped queue admission" })
  MiniTest.expect.equality(resumed:inspect().current_turn, 0)
  MiniTest.expect.equality(resumed:queue_inspect().revision, revision)
end

-- louiselm-ya8jy: a saved owner that is this very editor is proven gone by no
-- live queue here holding it, not by PID, so a same-editor resume can Send.
T["resuming in the same editor after the queue owner stopped drains the next Send"] = function()
  needs_owner_identity()
  local api, original = fixture(nil, nil, "echo")
  assert(admit(original, "before"))
  wait_for(function()
    return original:inspect().current_turn == 1 and original:inspect().status == "ready"
  end)
  local acp_id = assert(original:inspect().acp_session_id)
  assert(original:abandon())
  local resumed = assert(api:load_session("mock", acp_id, { cwd = nvim.fn.getcwd() }))
  wait_for(function()
    return resumed:inspect().status == "ready"
  end)
  local queue = resumed:queue_inspect()
  MiniTest.expect.equality({ queue.paused, queue.uncertain, queue.reason }, { false, false, nil })
  local before = resumed:inspect().current_turn
  assert(admit(resumed, "after resume"))
  wait_for(function()
    return resumed:inspect().current_turn == before + 1
  end)
end

T["VimLeavePre retains the saved queue for paused restart recovery"] = function()
  needs_owner_identity()
  local directory = nvim.fn.tempname()
  local acp_id = crash_editor(directory, true, true)
  local _, restored = fixture(directory, acp_id)
  local queue = restored:queue_inspect()
  MiniTest.expect.equality(queue.entries[1].display_text, "saved for review")
  MiniTest.expect.equality(queue.paused, true)
  MiniTest.expect.equality(queue.uncertain, false)
  MiniTest.expect.equality(restored:inspect().current_turn, 0)
end

local function resend_and_quit(directory, options)
  options = options or {}
  local process = nvim.system({
    nvim.v.progpath,
    "--headless",
    "--noplugin",
    "-u",
    "tests/minimal_init.lua",
    "-c",
    "luafile tests/fixtures/queue_resend_exit.lua",
    "-c",
    "cquit",
  }, {
    text = true,
    env = {
      LOUISELM_QUEUE_TEST_DIR = directory,
      LOUISELM_QUEUE_TEST_LOCK = options.locked and "1" or "0",
      LOUISELM_QUEUE_TEST_UNSAFE = options.unsafe and "1" or "0",
      LOUISELM_QUEUE_TEST_OTHER_UNRESOLVED = options.other_unresolved and "1" or "0",
      LOUISELM_QUEUE_TEST_OTHER_PREPARING = options.other_preparing and "1" or "0",
      LOUISELM_QUEUE_TEST_PEER_RESULT = options.peer_result and "1" or "0",
    },
    timeout = 25000,
  })
  MiniTest.finally(function()
    if not process:is_closing() then
      process:kill(9)
      process:wait()
    end
  end)
  local result = process:wait()
  assert(result.code == 0, result.stderr)
  return result
end

local function recorded_outcomes(path, turn_id)
  -- The exiting editor's ordinary drain and detached writer can both commit
  -- the same outcome. Match the production read timeout if one is still writing.
  local recorded = nvim
    .system({
      "sqlite3",
      "-readonly",
      "-json",
      "-init",
      "/dev/null",
      path,
      ".timeout 1000",
      "SELECT json_extract(data,'$.outcome') AS outcome, json_extract(data,'$.peer_response') AS peer_response"
        .. " FROM turn_events WHERE kind='outcome' AND turn_id='"
        .. turn_id
        .. "';",
    }, { text = true })
    :wait()
  assert(recorded.code == 0, recorded.stderr)
  return nvim.json.decode(recorded.stdout)
end

for _, scenario in ipairs({
  { name = "", options = {} },
  { name = " while recording is locked", options = { locked = true } },
  { name = " while another Session is preparing", options = { other_preparing = true } },
}) do
  T["quitting during an explicit resend preserves review" .. scenario.name] = function()
    needs_owner_identity()
    local directory = nvim.fn.tempname()
    local acp_id = crash_editor(directory, false, false, "disposed_active")
    resend_and_quit(directory, scenario.options)
    local _, restored = fixture(directory, acp_id, "hold")
    local queue = restored:queue_inspect()
    MiniTest.expect.equality(queue.active.display_text, "interrupted instruction")
    MiniTest.expect.equality(queue.recovery_review, true)
    local outcomes = recorded_outcomes(restored.owner.recording.path, queue.active_turn_id)
    MiniTest.expect.equality(outcomes, { { outcome = "disposed", peer_response = 0 } })
    MiniTest.expect.equality(restored:inspect().current_turn, 0)
    nvim.wait(100)
    MiniTest.expect.equality(restored:inspect().current_turn, 0)
    assert(change(function(callback)
      return restored:queue_resolve_active(queue.active.id, queue.revision, "drop", callback)
    end))
    MiniTest.expect.equality(restored:queue_inspect().active, nil)
    local decisions = nvim
      .system({
        "sqlite3",
        "-readonly",
        "-json",
        restored.owner.queue_store.path,
        "SELECT choice FROM queue_decisions ORDER BY rowid;",
      }, { text = true })
      :wait()
    assert(decisions.code == 0, decisions.stderr)
    MiniTest.expect.equality(nvim.json.decode(decisions.stdout), { { choice = "resend" }, { choice = "drop" } })
  end
end

T["quitting as the peer completes preserves its terminal evidence without replay"] = function()
  needs_owner_identity()
  local directory = nvim.fn.tempname()
  local acp_id = crash_editor(directory, false, false, "disposed_active")
  resend_and_quit(directory, { peer_result = true })
  local _, restored = fixture(directory, acp_id, "hold")
  local queue = restored:queue_inspect()
  MiniTest.expect.equality({ queue.active, queue.uncertain }, { nil, false })
  MiniTest.expect.equality(restored:inspect().current_turn, 0)
  local turn_id = assert(nvim.fn.readfile(directory .. "/resent-turn")[1])
  local outcomes = recorded_outcomes(restored.owner.recording.path, turn_id)
  MiniTest.expect.equality(outcomes, { { outcome = "completed", peer_response = 1 } })
end

T["an exit recording refusal leaves the interrupted queue blocked without replay"] = function()
  needs_owner_identity()
  local directory = nvim.fn.tempname()
  local acp_id = crash_editor(directory, false, false, "disposed_active")
  local result = resend_and_quit(directory, { unsafe = true })
  assert(result.stderr:find("Session stop evidence unavailable", 1, true), result.stderr)
  assert(nvim.uv.fs_chmod(directory .. "/turns.sqlite3", 384))
  local _, restored = fixture(directory, acp_id, "hold")
  local queue = restored:queue_inspect()
  MiniTest.expect.equality({ queue.uncertain, queue.recovery_review }, { true, nil })
  local accepted, err = restored:enqueue("new instruction", function() end)
  MiniTest.expect.equality({ accepted, err }, { false, "saved queue has unresolved turn outcomes" })
  MiniTest.expect.equality(restored:inspect().current_turn, 0)
end

T["a different unresolved turn still blocks recovery after exit"] = function()
  needs_owner_identity()
  local directory = nvim.fn.tempname()
  local acp_id = crash_editor(directory, false, false, "disposed_active")
  resend_and_quit(directory, { other_unresolved = true })
  local _, restored = fixture(directory, acp_id, "hold")
  local queue = restored:queue_inspect()
  MiniTest.expect.equality({ queue.uncertain, queue.recovery_review }, { true, nil })
  local accepted, err = restored:enqueue("new instruction", function() end)
  MiniTest.expect.equality({ accepted, err }, { false, "saved queue has unresolved turn outcomes" })
  MiniTest.expect.equality(restored:inspect().current_turn, 0)
end

T["normal replacement completion releases an empty queue for the next desktop Send"] = function()
  local _, session = fixture()
  local permissions = {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    end
  end)
  local target = assert(session:prompt("active"))
  wait_for(function()
    return #permissions == 1
  end)
  assert(session:stop_and_send(target, "replacement", function() end))
  wait_for(function()
    return #permissions == 2
  end)
  assert(permissions[2].respond({ outcome = { outcome = "selected", optionId = "allow-once" } }))
  wait_for(function()
    local state = session:queue_inspect()
    return session:inspect().status == "ready" and state.replacement == nil and not state.pending
  end)
  local queue = session:queue_inspect()
  MiniTest.expect.equality({ queue.paused, queue.reason }, { false, nil })
  assert(admit(session, "next"))
  wait_for(function()
    return #permissions == 3
  end)
  MiniTest.expect.equality(session:queue_inspect().active.display_text, "next")
end

T["Stop-and-send waits for cancellation and keeps ordinary work paused"] = function()
  local holding, release, released = true, nil, false
  MiniTest.finally(function()
    holding = false
    if release ~= nil and not released then
      release()
    end
  end)
  local _, session = fixture()
  local permissions, dispatched = {}, {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    elseif event.type == "prompt_dispatched" then
      dispatched[#dispatched + 1] = event.data
    end
  end)
  assert(session:prompt("active"))
  wait_for(function()
    return #permissions == 1
  end)
  local target = assert(session:inspect().turn_id)
  assert(admit(session, "ordinary waiting"))
  local replacement = { { type = "text", text = "reviewed replacement" } }
  local accepted, failure
  assert(session:stop_and_send(target, replacement, function(id, err)
    accepted, failure = id, err
  end, nil, "reviewed replacement", {}))
  replacement[1].text = "changed after submission"
  wait_for(function()
    return accepted ~= nil or failure ~= nil
  end)
  assert(accepted, failure)
  wait_for(function()
    return #dispatched == 2 and #permissions == 2
  end)
  MiniTest.expect.equality(dispatched[2].prompt[1].text, "reviewed replacement")
  local queue = session:queue_inspect()
  MiniTest.expect.equality(queue.paused, true)
  MiniTest.expect.equality(queue.entries[1].display_text, "ordinary waiting")
  wait_for(function()
    local current = session:queue_inspect()
    return current.replacement ~= nil and current.replacement.status == "dispatched" and not current.pending
  end)
  local store = session.owner.queue_store
  local save = store.save
  -- Hold the real completion write's acknowledgement to order Continue behind it.
  store.save = function(self, id, revision, snapshot, callback)
    if snapshot.state.replacement == nil and not snapshot.state.disposed and release == nil then
      save(self, id, revision, snapshot, function(err)
        if not holding then
          callback(err)
          return
        end
        release = function()
          released = true
          nvim.schedule(function()
            callback(err)
          end)
        end
      end)
    else
      save(self, id, revision, snapshot, callback)
    end
  end
  assert(permissions[2].respond({ outcome = { outcome = "selected", optionId = "allow-once" } }))
  wait_for(function()
    return session:inspect().status == "ready" and release ~= nil
  end)
  MiniTest.expect.equality(#dispatched, 2)
  local stale = session:queue_inspect()
  MiniTest.expect.equality(stale.pending, true)
  MiniTest.expect.equality(stale.replacement.status, "dispatched")
  MiniTest.expect.equality(stale.replacement.cancellation, "acknowledged")
  local done, changed, err
  assert(session:queue_continue(stale.revision, function(ok, failure_message)
    done, changed, err = true, ok, failure_message
  end))
  assert(release)()
  wait_for(function()
    return done
  end)
  MiniTest.expect.equality({ changed, err }, { false, "queue changed; review it again" })
  wait_for(function()
    local current = session:queue_inspect()
    return current.replacement == nil and not current.pending
  end)
  local completed = session:queue_inspect()
  MiniTest.expect.equality(completed.revision, stale.revision + 1)
  MiniTest.expect.equality(completed.paused, true)
  MiniTest.expect.equality(completed.entries[1].display_text, "ordinary waiting")
  assert(change(function(callback)
    return session:queue_continue(completed.revision, callback)
  end))
  wait_for(function()
    return #dispatched == 3
  end)
  MiniTest.expect.equality(dispatched[3].display_text, "ordinary waiting")
end

T["a full queue reserves one replacement and old Stops cannot cancel its new turn"] = function()
  local _, session = fixture(nil, nil, "hold")
  local dispatched = {}
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched[#dispatched + 1] = event.data
    end
  end)
  local target = assert(session:prompt("active"))
  wait_for(function()
    return #dispatched == 1
  end)
  for i = 1, 20 do
    assert(admit(session, "waiting " .. i))
  end
  local client = assert(session.client)
  local original_cancel, held = client.cancel, nil
  client.cancel = function(_, params)
    held = params
    return true
  end
  local accepted
  assert(session:stop_and_send(target, "replacement", function(id)
    accepted = id
  end))
  wait_for(function()
    return accepted ~= nil and held ~= nil
  end)
  MiniTest.expect.equality(#session:queue_inspect().entries, 20)
  MiniTest.expect.equality(#dispatched, 1)
  wait_for(function()
    return session:queue_inspect().replacement.cancellation == "requested"
  end)
  local second, second_error = session:stop_and_send(target, "competing", function() end)
  MiniTest.expect.equality(second, false)
  assert(second_error ~= nil)
  local continued, continue_error = change(function(callback)
    return session:queue_continue(session:queue_inspect().revision, callback)
  end)
  MiniTest.expect.equality({ continued, continue_error }, { false, "replacement requires review" })
  client.cancel = original_cancel
  assert(original_cancel(client, assert(held)))
  wait_for(function()
    return #dispatched == 2
  end)
  local stopped, stale_error = session:stop(target)
  MiniTest.expect.equality({ stopped, stale_error }, { false, "turn changed; review it again" })
  MiniTest.expect.equality(session:inspect().turn_id, dispatched[2].turn_id)
  MiniTest.expect.equality(session:queue_inspect().paused, true)
  MiniTest.expect.equality(#session:queue_inspect().entries, 20)
end

T["a queued active turn settles before its replacement is dispatched"] = function()
  local _, session = fixture()
  local permissions, dispatched = {}, {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    elseif event.type == "prompt_dispatched" then
      dispatched[#dispatched + 1] = event.data
    end
  end)
  assert(admit(session, "active queued entry"))
  wait_for(function()
    return #permissions == 1
  end)
  local target = assert(session:inspect().turn_id)
  assert(admit(session, "older waiting entry"))
  assert(session:stop_and_send(target, "replacement", function() end))
  wait_for(function()
    return #dispatched == 2 and #permissions == 2
  end)
  MiniTest.expect.equality(dispatched[2].display_text, "replacement")
  MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "older waiting entry")
  MiniTest.expect.equality(session:queue_inspect().paused, true)
end

T["replacement preserves the configured automatic permission policy"] = function()
  local evaluations = 0
  local policy = {
    name = "fixture-policy",
    evaluate = function()
      evaluations = evaluations + 1
      return evaluations == 1 and "ask" or "allow"
    end,
  }
  local _, session = fixture(nil, nil, "permission", nil, policy)
  local permissions, dispatched = 0, 0
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions = permissions + 1
    elseif event.type == "prompt_dispatched" then
      dispatched = dispatched + 1
    end
  end)
  local target = assert(session:prompt("active"))
  wait_for(function()
    return permissions == 1
  end)
  assert(session:stop_and_send(target, "auto-approved replacement", function() end))
  wait_for(function()
    return dispatched == 2 and session:inspect().status == "ready"
  end)
  MiniTest.expect.equality(evaluations, 2)
  MiniTest.expect.equality(permissions, 1)
  MiniTest.expect.equality(session:queue_inspect().paused, true)
end

T["ordinary completion after a cancellation request leaves the replacement unsent"] = function()
  local _, session = fixture()
  local permission, dispatched
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    elseif event.type == "prompt_dispatched" then
      dispatched = (dispatched or 0) + 1
    end
  end)
  local target = assert(session:prompt("active"))
  wait_for(function()
    return permission ~= nil
  end)
  local client = assert(session.client)
  local original_cancel = client.cancel
  client.cancel = function()
    return true
  end
  local accepted
  assert(session:stop_and_send(target, "must remain unsent", function(id)
    accepted = id
  end))
  wait_for(function()
    local replacement = session:queue_inspect().replacement
    return accepted ~= nil and replacement ~= nil and replacement.status == "unsent"
  end)
  client.cancel = original_cancel
  MiniTest.expect.equality(dispatched, 1)
  MiniTest.expect.equality(session:queue_inspect().replacement.reason, "target did not acknowledge cancellation")
  MiniTest.expect.equality(session:queue_inspect().replacement.cancellation, "completed")
  wait_for(function()
    local stop = session:queue_inspect().stop
    return stop ~= nil and stop.status == "completed"
  end)
  MiniTest.expect.equality(session:queue_inspect().paused, true)
  local queue = session:queue_inspect()
  assert(change(function(callback)
    return session:queue_cancel(queue.replacement.entry.id, queue.revision, callback)
  end))
  assert(change(function(callback)
    return session:queue_continue(session:queue_inspect().revision, callback)
  end))
end

T["local cancellation before prompt dispatch is not an Agent acknowledgement"] = function()
  local _, session = fixture(nil, nil, "hold")
  local recording = session.owner.recording
  local flush, pending = recording.flush, nil
  recording.flush = function(_, callback)
    pending = callback
  end
  local dispatched = 0
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched = dispatched + 1
    end
  end)
  local target = assert(session:prompt("never sent"))
  assert(session:stop_and_send(target, "replacement", function() end))
  wait_for(function()
    local replacement = session:queue_inspect().replacement
    return replacement ~= nil and replacement.status == "unsent"
  end)
  recording.flush = flush
  assert(pending)()
  nvim.wait(50)
  MiniTest.expect.equality(dispatched, 0)
  MiniTest.expect.equality(session:queue_inspect().replacement.cancellation, "not_sent")
  wait_for(function()
    local stop = session:queue_inspect().stop
    return stop ~= nil and stop.status == "not_sent"
  end)
  MiniTest.expect.equality(
    session:queue_inspect().replacement.reason,
    "target was not sent; cancellation was not acknowledged"
  )
end

T["lost Agent response leaves cancellation unknown and the replacement unsent"] = function()
  local _, session = fixture(nil, nil, "hold")
  local dispatched = 0
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched = dispatched + 1
    end
  end)
  local target = assert(session:prompt("active"))
  wait_for(function()
    return dispatched == 1
  end)
  local client = assert(session.client)
  client.cancel = function()
    return true
  end
  assert(session:stop_and_send(target, "replacement", function() end))
  wait_for(function()
    local replacement = session:queue_inspect().replacement
    return replacement ~= nil and replacement.cancellation == "requested"
  end)
  client.transport.handle:kill("sigkill")
  wait_for(function()
    local replacement = session:queue_inspect().replacement
    return session:inspect().status == "error"
      and replacement ~= nil
      and replacement.status == "unsent"
      and replacement.cancellation == "unknown"
  end)
  MiniTest.expect.equality(dispatched, 1)
  MiniTest.expect.equality(session:queue_inspect().paused, true)
  wait_for(function()
    local stop = session:queue_inspect().stop
    return stop ~= nil and stop.status == "unknown"
  end)
end

T["Disposal retains the reserved replacement as unsent with unknown cancellation"] = function()
  local _, session = fixture(nil, nil, "hold")
  local dispatched = 0
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched = dispatched + 1
    end
  end)
  local target = assert(session:prompt("active"))
  wait_for(function()
    return dispatched == 1
  end)
  local client = assert(session.client)
  client.cancel = function()
    return true
  end
  assert(session:stop_and_send(target, "reserved replacement", function() end))
  wait_for(function()
    local replacement = session:queue_inspect().replacement
    return replacement ~= nil and replacement.cancellation == "requested" and not session:queue_inspect().pending
  end)
  local disposed, failure
  assert(session:dispose(nil, function(ok, err)
    disposed, failure = ok, err
  end))
  wait_for(function()
    return disposed ~= nil
  end)
  assert(disposed, failure)
  local queue = session:queue_inspect()
  MiniTest.expect.equality(queue.paused, true)
  MiniTest.expect.equality(queue.replacement.status, "unsent")
  MiniTest.expect.equality(queue.replacement.cancellation, "unknown")
  MiniTest.expect.equality(dispatched, 1)
end

T["Disposal keeps a dispatched replacement outcome unknown"] = function()
  local _, session = fixture(nil, nil, "hold")
  local dispatched = 0
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched = dispatched + 1
    end
  end)
  local target = assert(session:prompt("active"))
  wait_for(function()
    return dispatched == 1
  end)
  assert(session:stop_and_send(target, "replacement", function() end))
  wait_for(function()
    local queue = session:queue_inspect()
    return dispatched == 2
      and queue.replacement ~= nil
      and queue.replacement.status == "dispatched"
      and not queue.pending
  end)
  local disposed, failure
  assert(session:dispose(nil, function(ok, err)
    disposed, failure = ok, err
  end))
  wait_for(function()
    return disposed ~= nil
  end)
  assert(disposed, failure)
  local queue = session:queue_inspect()
  MiniTest.expect.equality(queue.paused, true)
  MiniTest.expect.equality(queue.uncertain, true)
  MiniTest.expect.equality(queue.replacement.status, "uncertain")
  MiniTest.expect.equality(queue.replacement.cancellation, "acknowledged")
end

T["plain Stop wins while the replacement dispatch fence is awaiting storage"] = function()
  local _, session = fixture(nil, nil, "hold")
  local dispatched = 0
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched = dispatched + 1
    end
  end)
  local target = assert(session:prompt("active"))
  wait_for(function()
    return dispatched == 1
  end)
  assert(admit(session, "ordinary waiting"))
  local store = session.owner.queue_store
  local save, release = store.save, nil
  store.save = function(owner, id, revision, snapshot, callback)
    if snapshot.state.replacement ~= nil and snapshot.state.replacement.status == "admitting" and release == nil then
      save(owner, id, revision, snapshot, function(err)
        release = function()
          callback(err)
        end
      end)
    else
      save(owner, id, revision, snapshot, callback)
    end
  end
  assert(session:stop_and_send(target, "replacement", function() end))
  wait_for(function()
    return release ~= nil
  end)
  assert(session:stop(target))
  assert(release)()
  wait_for(function()
    local replacement = session:queue_inspect().replacement
    return replacement ~= nil and replacement.status == "unsent" and not session:queue_inspect().pending
  end)
  MiniTest.expect.equality(dispatched, 1)
  MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "ordinary waiting")
  MiniTest.expect.equality(session:queue_inspect().paused, true)
end

T["plain Stop can veto after replacement admission but before its transport write"] = function()
  local _, session = fixture(nil, nil, "hold")
  local dispatched, target, stopped = 0, nil, false
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched = dispatched + 1
    elseif
      event.type == "state_changed"
      and event.data.status == "preparing"
      and target ~= nil
      and session:inspect().turn_id ~= target
    then
      stopped = session:stop(target)
    end
  end)
  target = assert(session:prompt("active"))
  wait_for(function()
    return dispatched == 1
  end)
  assert(session:stop_and_send(target, "replacement", function() end))
  wait_for(function()
    local replacement = session:queue_inspect().replacement
    return stopped and replacement ~= nil and replacement.status == "unsent" and not session:queue_inspect().pending
  end)
  MiniTest.expect.equality(dispatched, 1)
  MiniTest.expect.equality(session:queue_inspect().paused, true)
end

T["lost reservation reply retains the proposed replacement without cancelling"] = function()
  local _, session = fixture(nil, nil, "hold")
  local dispatched = 0
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched = dispatched + 1
    end
  end)
  local target = assert(session:prompt("active"))
  wait_for(function()
    return dispatched == 1
  end)
  assert(admit(session, "waiting"))
  local store, original = session.owner.queue_store, session.owner.queue_store.save
  store.save = function(owner, id, revision, snapshot, callback)
    if snapshot.state.replacement ~= nil then
      original(owner, id, revision, snapshot, function(err)
        assert(err == nil)
        callback("reservation acknowledgement lost")
      end)
    else
      original(owner, id, revision, snapshot, callback)
    end
  end
  local accepted, failure
  assert(session:stop_and_send(target, "retain this replacement", function(id, err)
    accepted, failure = id, err
  end))
  wait_for(function()
    return failure ~= nil
  end)
  local state = session:queue_inspect()
  MiniTest.expect.equality(accepted, nil)
  MiniTest.expect.equality(failure, "reservation acknowledgement lost")
  MiniTest.expect.equality(state.uncertain, true)
  MiniTest.expect.equality(state.uncertain_proposal.replacement.entry.display_text, "retain this replacement")
  MiniTest.expect.equality(session:inspect().status, "prompting")
  MiniTest.expect.equality(dispatched, 1)
end

T["an old Stop cannot retarget a newer turn after a reentrant veto"] = function()
  local _, session = fixture(nil, nil, "hold")
  local target, newer, late_error, attempted, dispatched = nil, nil, nil, false, 0
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched = dispatched + 1
    elseif
      event.type == "state_changed"
      and event.data.status == "preparing"
      and target ~= nil
      and session:inspect().turn_id ~= target
      and not attempted
    then
      attempted = true
      assert(session:stop(target))
      newer = assert(session:prompt("independent new turn"))
      local stopped
      stopped, late_error = session:stop(target)
      MiniTest.expect.equality(stopped, false)
    end
  end)
  target = assert(session:prompt("active"))
  wait_for(function()
    return dispatched == 1
  end)
  assert(session:stop_and_send(target, "replacement", function() end))
  wait_for(function()
    return newer ~= nil and dispatched == 2
  end)
  MiniTest.expect.equality(late_error, "turn changed; review it again")
  MiniTest.expect.equality(session:inspect().turn_id, newer)
  MiniTest.expect.equality(session:inspect().status, "prompting")
end

T["crash never replays reserved or possibly dispatched replacements"] = function()
  for _, phase in ipairs({ "cancelling", "admitting", "dispatched" }) do
    local directory = nvim.fn.tempname()
    local acp_id = crash_editor(directory, false, false, phase)
    local _, restored = fixture(directory, acp_id)
    local queue = restored:queue_inspect()
    MiniTest.expect.equality(queue.paused, true)
    MiniTest.expect.equality(queue.uncertain, true)
    MiniTest.expect.equality(queue.entries[1].display_text, "saved for review")
    MiniTest.expect.equality(queue.replacement.entry.display_text, "saved replacement")
    MiniTest.expect.equality(queue.replacement.status, phase == "cancelling" and "unsent" or "uncertain")
    MiniTest.expect.equality(queue.replacement.cancellation, phase == "cancelling" and "unknown" or "acknowledged")
    MiniTest.expect.equality(restored:queue_continue(queue.revision, function() end), false)
    nvim.wait(50)
    MiniTest.expect.equality(restored:inspect().current_turn, 0)
  end
end

local function interrupted_queue(revision)
  local directory = nvim.fn.tempname() .. " #?%"
  local acp_id = crash_editor(directory, false, false, "interrupt_" .. revision)
  local database = directory .. "/queues/queues.sqlite3"
  local probe = nvim
    .system({ "sqlite3", "-readonly", "-init", "/dev/null", database, "SELECT revision FROM queues;" }, { text = true })
    :wait()
  assert(probe.code ~= 0 and probe.stderr:find("(8)", 1, true), "expected a hot rollback journal")
  return directory, acp_id, database .. "-journal"
end

for revision = 3, 5 do
  T["Resume rolls back interrupted queue revision " .. revision .. " without replay"] = function()
    needs_owner_identity()
    local directory, acp_id, journal = interrupted_queue(revision)
    local _, restored = fixture(directory, acp_id)
    local queue = restored:queue_inspect()
    MiniTest.expect.equality({ queue.paused, queue.uncertain }, { true, true })
    MiniTest.expect.equality({ restored:queue_continue(queue.revision, function() end) }, { false, queue.reason })
    nvim.wait(50)
    MiniTest.expect.equality(restored:inspect().current_turn, 0)
    MiniTest.expect.equality({ queue.revision, #queue.entries, queue.reason }, {
      revision - 1,
      1,
      "saved queue has unresolved turn outcomes",
    })
    MiniTest.expect.equality(queue.entries[1].prompt, "saved for review")
    MiniTest.expect.equality(queue.replacement.entry.prompt, "saved replacement")
    MiniTest.expect.equality(queue.entries[1].display_text, "saved for review")
    MiniTest.expect.equality(queue.replacement.entry.display_text, "saved replacement")
    MiniTest.expect.equality({ queue.replacement.status, queue.replacement.cancellation }, { "unsent", "unknown" })
    MiniTest.expect.equality(nvim.uv.fs_lstat(journal), nil)
  end
end

T["Resume refuses a nonprivate hot journal before rollback"] = function()
  local directory, acp_id, journal = interrupted_queue(3)
  assert(nvim.uv.fs_chmod(journal, 420))
  local _, restored = fixture(directory, acp_id)
  local queue = restored:queue_inspect()
  MiniTest.expect.equality(queue.reason, "saved queue storage is unavailable or not private")
  MiniTest.expect.equality({ queue.paused, queue.uncertain, #queue.entries }, { true, true, 0 })
  MiniTest.expect.equality(restored:queue_continue(queue.revision, function() end), false)
  MiniTest.expect.equality(restored:inspect().current_turn, 0)
  assert(nvim.uv.fs_lstat(journal))
end

T["two desktop views keep private drafts when replacements compete"] = function()
  local api, session = fixture(nil, nil, "hold")
  local dispatched = {}
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched[#dispatched + 1] = event.data
    end
  end)
  local first = assert(Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false }))
  local second = assert(Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false }))
  MiniTest.finally(function()
    first:dispose()
    second:dispose()
  end)
  assert(first:attach(session))
  assert(second:attach(session))
  assert(session:prompt("active"))
  wait_for(function()
    return #dispatched == 1
  end)
  local first_view, second_view = first.views[session:inspect().id], second.views[session:inspect().id]
  assert(first:queue_context({ label = "first", text = "first private context" }))
  assert(first:queue_context({ label = "erased", text = "do not send" }))
  assert(second:queue_context({ label = "second", text = "second private context" }))
  first_view.renderer:replace_prompt("[context: first] reviewed first draft")
  local private = "[context: second] private second draft"
  second_view.renderer:replace_prompt(private)
  local client = assert(session.client)
  local original_cancel, held = client.cancel, nil
  client.cancel = function(_, params)
    held = params
    return true
  end
  assert(first:stop_and_send())
  wait_for(function()
    return held ~= nil and session:queue_inspect().replacement ~= nil
  end)
  local accepted = second:stop_and_send()
  MiniTest.expect.equality(accepted, nil)
  MiniTest.expect.equality(second_view.renderer:prompt_text(), private)
  MiniTest.expect.equality(second_view.draft.contexts[1].text, "second private context")
  first_view.renderer:replace_prompt("new first draft")
  client.cancel = original_cancel
  assert(original_cancel(client, assert(held)))
  wait_for(function()
    return #dispatched == 2
  end)
  MiniTest.expect.equality(dispatched[2].prompt, {
    { type = "text", text = "first private context" },
    { type = "text", text = "reviewed first draft" },
  })
  MiniTest.expect.equality(first_view.renderer:prompt_text(), "new first draft")
  MiniTest.expect.equality(second_view.renderer:prompt_text(), private)
  first:dispose()
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(second_view.renderer.buffer), true)
  MiniTest.expect.equality(session:inspect().status, "prompting")
  MiniTest.expect.equality(second_view.renderer:prompt_text(), private)
end

T["disposing one desktop view does not answer another view's permission"] = function()
  local api, session = fixture()
  local function decisions(visible)
    return Decisions.new({
      is_visible = function()
        return visible
      end,
      is_live = function()
        return true
      end,
      report_error = function() end,
      resolved = function() end,
    })
  end
  local first_decisions, second_decisions = decisions(false), decisions(false)
  local first = assert(
    Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false, decisions = first_decisions })
  )
  local second = assert(
    Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false, decisions = second_decisions })
  )
  MiniTest.finally(function()
    first:dispose()
    second:dispose()
    first_decisions:dispose()
    second_decisions:dispose()
  end)
  assert(first:attach(session))
  local permission
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)
  assert(session:prompt("request a decision"))
  wait_for(function()
    return permission ~= nil
  end)
  assert(second:attach(session))
  local request_id = permission.data.request_id
  wait_for(function()
    return second_decisions:has_request(session, request_id, false)
  end)
  first:dispose()
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
  assert(permission.respond({ outcome = { outcome = "selected", optionId = "allow-once" } }))
  wait_for(function()
    return not second_decisions:has_request(session, request_id, false)
  end)
end

T["disposing one desktop view keeps a typed interaction in the other"] = function()
  local api, session = fixture(nil, nil, "echo", nvim.fn.getcwd() .. "/tests/fixtures/grok_ask_user_question.json")
  local function decisions(visible)
    return Decisions.new({
      is_visible = function()
        return visible
      end,
      is_live = function()
        return true
      end,
      report_error = function() end,
      resolved = function() end,
    })
  end
  local first_decisions, second_decisions = decisions(false), decisions(false)
  local first = assert(
    Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false, decisions = first_decisions })
  )
  local second = assert(
    Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false, decisions = second_decisions })
  )
  MiniTest.finally(function()
    first:dispose()
    second:dispose()
    first_decisions:dispose()
    second_decisions:dispose()
  end)
  assert(first:attach(session))
  local interaction
  session:on(function(event)
    if event.type == "interaction_requested" then
      interaction = event
    end
  end)
  assert(session:prompt("request an interaction"))
  wait_for(function()
    return interaction ~= nil
  end)
  assert(second:attach(session))
  local request_id = interaction.data.request_id
  wait_for(function()
    return second_decisions:has_request(session, request_id, true)
  end)
  first:dispose()
  MiniTest.expect.equality(#session.interactions, 1)
  assert(interaction.respond({ outcome = "cancelled" }))
  wait_for(function()
    return not second_decisions:has_request(session, request_id, true)
  end)
end

T["a desktop view cannot steal a headless interaction claim"] = function()
  local api, session = fixture(nil, nil, "echo", nvim.fn.getcwd() .. "/tests/fixtures/grok_ask_user_question.json")
  local interaction
  session:on(function(event)
    if event.type == "interaction_requested" then
      assert(event.claim())
      interaction = event
    end
  end)
  assert(session:prompt("request an interaction"))
  wait_for(function()
    return interaction ~= nil
  end)
  local decisions = Decisions.new({
    is_visible = function()
      return false
    end,
    is_live = function()
      return true
    end,
    report_error = function() end,
    resolved = function() end,
  })
  local chat =
    assert(Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false, decisions = decisions }))
  MiniTest.finally(function()
    chat:dispose()
    decisions:dispose()
  end)
  assert(chat:attach(session))
  MiniTest.expect.equality(decisions:has_request(session, interaction.data.request_id, true), false)
  assert(interaction.respond({ outcome = "cancelled" }))
end

T["a shared decision controller survives its creating Chat view"] = function()
  local api, session = fixture()
  local first = assert(Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false }))
  local second = assert(
    Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false, decisions = first.decisions })
  )
  MiniTest.finally(function()
    first:dispose()
    second:dispose()
  end)
  assert(first:attach(session))
  assert(second:attach(session))
  nvim.api.nvim_set_current_buf(first.views[session:inspect().id].source_buffer)
  local permission
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)
  assert(session:prompt("request a decision"))
  wait_for(function()
    return permission ~= nil
  end)
  local request_id = permission.data.request_id
  assert(first.decisions:has_request(session, request_id, false))
  first:dispose()
  nvim.wait(50)
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
  assert(second.decisions:has_request(session, request_id, false))
  assert(permission.respond({ outcome = { outcome = "selected", optionId = "allow-once" } }))
  MiniTest.expect.equality(second.decisions:has_request(session, request_id, false), false)
end

T["Stop retires permission authority in both desktop views"] = function()
  local api, session = fixture()
  local function decisions()
    return Decisions.new({
      is_visible = function()
        return false
      end,
      is_live = function()
        return true
      end,
      report_error = function() end,
      resolved = function() end,
    })
  end
  local first_decisions, second_decisions = decisions(), decisions()
  local first = assert(
    Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false, decisions = first_decisions })
  )
  local second = assert(
    Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false, decisions = second_decisions })
  )
  MiniTest.finally(function()
    first:dispose()
    second:dispose()
    first_decisions:dispose()
    second_decisions:dispose()
  end)
  assert(first:attach(session))
  assert(second:attach(session))
  local permission
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)
  local target = assert(session:prompt("active"))
  wait_for(function()
    return permission ~= nil
  end)
  local request_id = permission.data.request_id
  assert(first_decisions:has_request(session, request_id, false))
  assert(second_decisions:has_request(session, request_id, false))
  assert(session:stop(target))
  MiniTest.expect.equality(first_decisions:has_request(session, request_id, false), false)
  MiniTest.expect.equality(second_decisions:has_request(session, request_id, false), false)
  local sent = permission.respond({ outcome = { outcome = "selected", optionId = "allow-once" } })
  MiniTest.expect.equality(sent, false)
  wait_for(function()
    return session:queue_inspect().paused
  end)
  MiniTest.expect.equality(session:queue_inspect().paused, true)
end

T["Session Disposal retires permission authority in every attached view"] = function()
  local api, session = fixture()
  local function decisions()
    return Decisions.new({
      is_visible = function()
        return false
      end,
      is_live = function()
        return true
      end,
      report_error = function() end,
      resolved = function() end,
    })
  end
  local first_decisions, second_decisions = decisions(), decisions()
  local first = assert(
    Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false, decisions = first_decisions })
  )
  local second = assert(
    Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false, decisions = second_decisions })
  )
  MiniTest.finally(function()
    first:dispose()
    second:dispose()
    first_decisions:dispose()
    second_decisions:dispose()
  end)
  assert(first:attach(session))
  assert(second:attach(session))
  local permission
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)
  assert(session:prompt("active"))
  wait_for(function()
    return permission ~= nil
  end)
  local request_id = permission.data.request_id
  assert(first_decisions:has_request(session, request_id, false))
  assert(second_decisions:has_request(session, request_id, false))
  assert(session:dispose())
  MiniTest.expect.equality(first_decisions:has_request(session, request_id, false), false)
  MiniTest.expect.equality(second_decisions:has_request(session, request_id, false), false)
  local sent = permission.respond({ outcome = { outcome = "selected", optionId = "allow-once" } })
  MiniTest.expect.equality(sent, false)
end

-- A different well-formed boot id proves the old owner is gone (louiselm-sm35e).
T["an owner from a previous boot is dead, missing boot evidence is live"] = function()
  needs_owner_identity()
  local QueueStore = require("louiselm.session.queue_store")
  local namespace = assert(nvim.uv.fs_readlink("/proc/self/ns/pid"))
  local boot = assert(io.open("/proc/sys/kernel/random/boot_id")):read("*l")
  local function dead(owner)
    local result
    QueueStore.new(nvim.fn.tempname()):owner_dead(owner, function(value)
      result = value
    end)
    wait_for(function()
      return result ~= nil
    end)
    return result
  end
  local previous = boot == "00000000-0000-0000-0000-000000000000" and "11111111-1111-1111-1111-111111111111"
    or "00000000-0000-0000-0000-000000000000"
  local pid = nvim.uv.os_getpid()
  MiniTest.expect.equality(dead({ pid = pid, boot = previous, namespace = namespace }), true)
  MiniTest.expect.equality(dead({ pid = pid, boot = boot, namespace = namespace }), false)
  MiniTest.expect.equality(dead({ pid = pid, namespace = namespace }), false)
  MiniTest.expect.equality(dead({ pid = pid, boot = "not-a-boot-id", namespace = namespace }), false)
end

T["a live owner cannot be displaced and a reused local ID cannot adopt its queue"] = function()
  local api, original = fixture()
  local permission
  original:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)
  assert(original:prompt("active"))
  wait_for(function()
    return permission ~= nil
  end)
  assert(admit(original, "owned by original"))
  local resumed = assert(api:load_session("mock", original:inspect().acp_session_id, { cwd = nvim.fn.getcwd() }))
  wait_for(function()
    return resumed:inspect().status == "ready"
  end)
  local queue = resumed:queue_inspect()
  MiniTest.expect.equality(queue.uncertain, true)
  MiniTest.expect.equality(queue.entries[1].display_text, "owned by original")
  MiniTest.expect.equality(resumed:queue_continue(queue.revision, function() end), false)
  local disposed, disposal_error
  assert(resumed:dispose(nil, function(ok, err)
    disposed, disposal_error = ok, err
  end))
  wait_for(function()
    return disposed ~= nil
  end)
  MiniTest.expect.equality(disposed, false)
  MiniTest.expect.equality(disposal_error, "saved queue ownership must be reconciled before Disposal can be confirmed")
  MiniTest.expect.equality(original:queue_inspect().entries[1].display_text, "owned by original")
  local _, new_session = fixture()
  MiniTest.expect.equality(new_session:inspect().id, original:inspect().id)
  MiniTest.expect.equality(new_session:queue_inspect().entries, {})
end

local function unreconciled_views()
  local api, original = fixture()
  local permission
  original:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)
  assert(original:prompt("active owner"))
  wait_for(function()
    return permission ~= nil
  end)
  local entry = assert(admit(original, "waiting"))
  assert(change(function(callback)
    return original:queue_cancel(entry, original:queue_inspect().revision, callback)
  end))
  local before = original:queue_inspect()
  local resumed = assert(api:load_session("mock", original:inspect().acp_session_id, { cwd = nvim.fn.getcwd() }))
  wait_for(function()
    return resumed:inspect().status == "ready"
  end)
  MiniTest.expect.equality(resumed:queue_inspect().uncertain, true)
  return api, original, resumed, before
end

for _, already_failed in ipairs({ false, true }) do
  T["an unreconciled chat view can close without fencing its live owner" .. (already_failed and " after a failed close" or "")] = function()
    local api, original, resumed, before = unreconciled_views()
    if already_failed then
      local done, disposed
      assert(resumed:dispose(nil, function(ok)
        done, disposed = true, ok
      end))
      wait_for(function()
        return done
      end)
      MiniTest.expect.equality(disposed, false)
    end
    local chat = assert(Chat.new(api))
    MiniTest.finally(function()
      chat:dispose()
    end)
    assert(chat:attach(resumed))
    local attention_cleared = false
    local attention = {
      session_disposed = function()
        attention_cleared = true
      end,
      session_failed = function() end,
      dispose = function() end,
    }
    ---@cast attention louiselm.ui.Attention
    chat.attention = attention
    local id = resumed:inspect().id
    assert(chat:close_session())
    MiniTest.expect.equality(
      nvim.wait(1500, function()
        return chat:buffer(id) == nil
      end, 10),
      true
    )
    MiniTest.expect.equality(api:get_session(id), nil)
    MiniTest.expect.equality(attention_cleared, false)
    MiniTest.expect.equality(resumed:inspect().status, "error")
    local retried, disposed_again
    assert(resumed:dispose(nil, function(ok)
      retried, disposed_again = true, ok
    end))
    wait_for(function()
      return retried
    end)
    MiniTest.expect.equality(disposed_again, false)
    local after = original:queue_inspect()
    MiniTest.expect.equality(
      { after.revision, after.entries, after.disposed },
      { before.revision, before.entries, nil }
    )
    MiniTest.expect.equality(original:inspect().status, "waiting_permission")
    local loaded, records, failure
    original.owner.queue_store:load("mock", original:inspect().acp_session_id, nvim.fn.getcwd(), function(value, err)
      loaded, records, failure = true, value, err
    end)
    wait_for(function()
      return loaded
    end)
    assert(records, failure)
    MiniTest.expect.equality(#records, 1)
    MiniTest.expect.equality({ records[1].state.revision, records[1].state.entries, records[1].state.disposed }, {
      before.revision,
      before.entries,
      nil,
    })
  end
end

T["each view of an unfenced local Session can close without touching the live owner"] = function()
  local api, original, resumed, before = unreconciled_views()
  local first, second = assert(Chat.new(api)), assert(Chat.new(api))
  MiniTest.finally(function()
    first:dispose()
    second:dispose()
  end)
  assert(first:attach(resumed))
  assert(second:attach(resumed))
  local id = resumed:inspect().id
  for _, chat in ipairs({ first, second }) do
    assert(chat:close_session())
    MiniTest.expect.equality(
      nvim.wait(1500, function()
        return chat:buffer(id) == nil
      end, 10),
      true
    )
  end
  MiniTest.expect.equality(api:get_session(id), nil)
  MiniTest.expect.equality(original:queue_inspect().revision, before.revision)
  MiniTest.expect.equality(original:inspect().status, "waiting_permission")
end

T["concurrent Disposal observers can release the same unfenced Session safely"] = function()
  local api, original, resumed, before = unreconciled_views()
  local id = resumed:inspect().id
  local results = {}
  for _ = 1, 2 do
    assert(resumed:dispose(nil, function(disposed, _, release_unfenced)
      assert(release_unfenced ~= nil)
      local released, err = release_unfenced()
      results[#results + 1] = { disposed = disposed, released = released, error = err }
    end))
  end
  wait_for(function()
    return #results == 2
  end)
  MiniTest.expect.equality(results, {
    { disposed = false, released = true },
    { disposed = false, released = true },
  })
  MiniTest.expect.equality(api:get_session(id), nil)
  MiniTest.expect.equality(original:queue_inspect().revision, before.revision)
end

T["resuming replaces an error view while retaining its unreconciled saved queue"] = function()
  local directory = nvim.fn.tempname()
  local acp_id = crash_editor(directory, false)
  local api, stopped = fixture(directory, acp_id)
  MiniTest.expect.equality(stopped:queue_inspect().uncertain, true)
  local failed, disposed
  assert(stopped:dispose(nil, function(ok)
    failed, disposed = true, ok
  end))
  wait_for(function()
    return failed
  end)
  MiniTest.expect.equality(disposed, false)
  local chat = assert(Chat.new(api))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(stopped))
  local old_id = stopped:inspect().id
  chat.views[old_id].renderer:replace_prompt("retained draft")
  assert(chat:resume_current_session())
  assert(
    nvim.wait(10000, function()
      return chat:buffer(old_id) == nil and chat.current_id ~= nil and chat.current_id ~= old_id
    end, 10),
    "resumed Session did not replace the error view"
  )
  local replacement = assert(chat.views[chat.current_id])
  MiniTest.expect.equality(replacement.renderer:prompt_text(), "retained draft")
  MiniTest.expect.equality(replacement.session:queue_inspect().entries[1].display_text, "saved for review")
  MiniTest.expect.equality(replacement.session:queue_inspect().uncertain, true)
  MiniTest.expect.equality(replacement.session:inspect().current_turn, 0)
end

T["an unconfirmed local shutdown never permits an unfenced release"] = function()
  local resumed, original_close
  MiniTest.finally(function()
    if resumed ~= nil and resumed.client ~= nil then
      resumed.client.close = original_close
      resumed.disposal_local_failure = nil
    end
  end)
  local _, _, current = unreconciled_views()
  resumed = current
  local client = assert(resumed.client)
  original_close = client.close
  client.close = function()
    return false, "synthetic process-close failure"
  end
  for _ = 1, 2 do
    local done, disposed, failure, release
    assert(resumed:dispose(nil, function(ok, err, release_unfenced)
      done, disposed, failure, release = true, ok, err, release_unfenced
    end))
    wait_for(function()
      return done
    end)
    MiniTest.expect.equality(disposed, false)
    assert(failure:find("synthetic process-close failure", 1, true))
    MiniTest.expect.equality(release, nil)
    client.close = original_close
  end
end

return T
