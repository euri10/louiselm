local MiniTest = require("mini.test")
local Control = require("louiselm.ui.session_control")
local Session = require("louiselm.session")
local Chat = require("louiselm.ui.chat")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()
local eq = MiniTest.expect.equality

local function await(predicate)
  assert(nvim.wait(6000, predicate, 5), "mock ACP did not settle")
end

-- Real Session identities with synthetic ACP peers and deterministic races.
local function fixture(unbound)
  local dir = nvim.fn.tempname()
  assert(nvim.fn.mkdir(dir, "p") == 1)
  local api = assert(Session.new({
    mock = {
      provider = "test",
      env = { LOUISELM_SYNTHETIC_COUNTS = dir },
      command = "python3",
      args = { nvim.fn.getcwd() .. "/tests/fixtures/session_progress_agent.py" },
    },
  }, nil, { usage_directory = dir .. "/usage" }))
  local chat = assert(Chat.new(api, { start_insert_on_switch = false }))
  local f = {}
  local owner = Control.new(api, function(session)
    assert(chat:attach(session, { background = true }))
    if f.on_attach then
      local err = f.on_attach(session)
      if err then
        return nil, err
      end
    end
    return chat:buffer(session.state.id)
  end)
  MiniTest.finally(function()
    if f.reset then
      f.reset()
    end
    owner:dispose()
    chat:dispose()
    assert(api:dispose())
    local flushed
    api:flush_recording(function(err)
      assert(not err)
      flushed = true
    end)
    await(function()
      return flushed
    end)
    nvim.fn.delete(dir, "rf")
  end)
  function f.inspect(id)
    return assert(owner:request({ action = "inspect", id = id or "launch", result = true }))
  end
  function f.start(id)
    return {
      action = "start",
      coordination = f.caller
        and { acp_session_id = f.caller.acp_session_id, issue = "test-1", scope = "Report checks" },
      id = id,
      agent = "mock",
      cwd = dir,
      prompt = "first",
      name = id,
      timeout_ms = false,
    }
  end
  local function launch(id)
    local result = assert(owner:request(f.start(id)))
    if result.phase == "pending" then
      assert(assert(owner:review_assignment(id)).decide("approve_once"))
    end
    await(function()
      return f.inspect(id).phase == "completed"
    end)
    return assert(api:get_session(f.inspect(id).session_id))
  end
  f.launch = launch
  function f.count()
    return #nvim.fn.readfile(dir .. "/" .. f.child.acp_session_id)
  end
  f.parent = launch("parent")
  if not unbound then
    f.caller = f.parent
  end
  f.child = launch("launch")
  f.caller = f.parent
  f.owner = owner
  f.chat = chat
  f.view = chat.views[f.child.state.id]
  f.req = {
    action = "followup",
    acp_session_id = f.parent.acp_session_id,
    id = "second",
    target = "launch",
    if_revision = f.inspect().live.coordination.revision,
    prompt = "Report checks",
  }
  return f
end

T["one reviewed instruction, independent receipt and retry"] = function()
  local f = fixture()
  local before = f.inspect()
  local pending = assert(f.owner:request(f.req))
  eq(pending.phase, "pending")
  eq(assert(f.owner:request(f.req)), pending)
  local review = assert(f.owner:review("second"))
  eq(review.prompt, f.req.prompt)
  eq(review.issue, "test-1")
  eq(review.scope, "Report checks")
  eq(review.previous_turn, before.turn_id)
  eq(review.child.identity, before.live.identity)
  eq(review.coordinator.identity, f.inspect("parent").live.identity)
  assert(review.decide("approve_once"))
  await(function()
    return f.inspect("second").phase == "completed"
  end)
  local sent = f.inspect("second")
  eq(sent.admission, "dispatched")
  eq(sent.delivery, "sent")
  eq(sent.result.text, "Report checks answer")
  eq(f.inspect().result, before.result)
  assert(sent.turn_id ~= before.turn_id)
  eq(assert(f.owner:request(f.req)).turn_id, sent.turn_id)
  eq(f.child.state.current_turn, 2)
end

local function refusal(expected, value, err)
  eq(value, nil)
  eq(err, expected)
end

local function proposal(f)
  assert(f.owner:request(f.req))
  return assert(f.owner:review(f.req.id))
end

T["declared IDs cannot cross owners or survive replacement and ambiguity"] = function()
  local f, other = fixture(), fixture()
  local request = f.start("fresh")
  request.coordination = { acp_session_id = other.parent.acp_session_id, issue = "test-1", scope = "read" }
  refusal("coordinator belongs to a different Session owner", f.owner:request(request))
  local id, saved = assert(f.parent.acp_session_id), other.parent.acp_session_id
  request.coordination.acp_session_id = id
  local proof = assert(require("louiselm.ui.coordination").declared(f.owner, id))
  assert(proof.valid())
  other.reset = function()
    other.parent.acp_session_id = saved
  end
  other.parent.acp_session_id = id
  refusal("2 live Sessions have ACP session id " .. id .. "; ask which one is calling", f.owner:request(request))
  eq(proof.valid(), false)
  other.reset()
  local child_id = f.child.acp_session_id
  f.reset = function()
    f.parent.acp_session_id, f.child.acp_session_id = id, child_id
  end
  f.parent.acp_session_id, f.child.acp_session_id = child_id, id
  eq(proof.valid(), false)
  eq(f.owner:knows(request.id), false)
end

T["follow-up and withdrawal pin the same live coordinator across both requests"] = function()
  local f, other = fixture(), fixture()
  local id = f.req.acp_session_id
  f.req.acp_session_id = other.parent.acp_session_id
  refusal("coordinator belongs to a different Session owner", f.owner:request(f.req))
  f.req.acp_session_id = id
  local review = proposal(f)
  local withdraw = { action = "withdraw", id = f.req.id, acp_session_id = id }
  local saved = other.parent.acp_session_id
  other.reset = function()
    other.parent.acp_session_id = saved
  end
  other.parent.acp_session_id = id
  for _, request in ipairs({ f.req, withdraw }) do
    refusal("2 live Sessions have ACP session id " .. id .. "; ask which one is calling", f.owner:request(request))
  end
  other.reset()
  local subject = f.parent.option_observer_id
  f.reset = function()
    f.parent.option_observer_id = subject
  end
  f.parent.option_observer_id = "replacement"
  for _, request in ipairs({ f.req, withdraw }) do
    refusal("different coordinator", f.owner:request(request))
  end
  refusal("verification lost", review.decide("approve_once"))
  eq(f.inspect(f.req.id).delivery, "not_sent")
  eq(f.count(), 1)
end

T["a rejected origin or assignment cannot fall back to an ordinary launch"] = function()
  local f = fixture()
  local request = f.start("fresh")
  request.coordination.acp_session_id = "missing"
  refusal("no live Session has ACP session id missing", f.owner:request(request))
  request.coordination.acp_session_id = f.parent.acp_session_id
  request.coordination.scope = ""
  refusal("coordination requires a scope of at most 65536 bytes", f.owner:request(request))
  request.coordination.scope = "Read"
  assert(f.owner:request(request))
  assert(assert(f.owner:review_assignment()).decide("approve_once"))
  request.action = "resume"
  await(function()
    local snapshot = f.inspect("fresh")
    assert(snapshot.phase ~= "failed", snapshot.error)
    return snapshot.phase == "completed"
  end)
  eq(f.inspect("fresh").live.coordination.coordinator, f.inspect("parent").live.identity)
end

T["assignment review pins the live coordinator through creation and transport"] = function()
  for _, stage in ipairs({ "pending", "creation", "writing", "uncertain" }) do
    local f = fixture()
    local request = f.start(stage)
    request.coordination = { acp_session_id = f.parent.acp_session_id, issue = "demo-1", scope = "Read" }
    if stage == "uncertain" then
      request.prompt = "lose reply"
    end
    eq(assert(f.owner:request(request)).phase, "pending")
    local review = assert(f.owner:review_assignment())
    local subject = f.parent.option_observer_id
    f.reset = function()
      f.parent.option_observer_id = subject
    end
    local function replace()
      f.parent.option_observer_id = "replacement"
    end
    f.on_attach = function(session)
      session:on(function(event)
        if stage == "writing" and event.type == "state_changed" and event.data.status == "prompting" then
          replace()
        end
      end)
    end
    if stage == "pending" then
      replace()
      refusal("verification lost", review.decide("approve_once"))
    else
      assert(review.decide("approve_once"))
      if stage == "creation" then
        replace()
      end
    end
    await(function()
      return f.inspect(stage).phase == "failed"
    end)
    local result = f.inspect(stage)
    if stage == "uncertain" then
      eq(result.delivery, "uncertain")
      eq(assert(f.owner:request(request)).turn_id, result.turn_id)
      eq(#nvim.fn.readfile(request.cwd .. "/" .. result.acp_session_id), 1)
    else
      eq(result.error, "verification lost")
      eq(result.delivery, "not_sent")
      if stage == "writing" then
        eq(result.admission, "not_sent")
        eq(nvim.fn.filereadable(request.cwd .. "/" .. result.acp_session_id), 0)
      else
        eq(result.session_id, nil)
      end
    end
    eq(f.owner.operations[stage].appointment, nil)
  end
end

T["changed or cancelled reviews never start a child"] = function()
  local f = fixture()
  for _, id in ipairs({ "changed", "cancelled" }) do
    assert(f.owner:request(f.start(id)))
    local review = assert(f.owner:review_assignment())
    if id == "changed" then
      review.requests[1].prompt = "different"
      refusal("assignment changed", review.decide("approve_once"))
    else
      assert(f.owner:request({ action = "cancel", id = id }))
      refusal("assignment already decided", review.decide("approve_once"))
    end
    eq(f.inspect(id).session_id, nil)
    eq(f.inspect(id).delivery, "not_sent")
  end
end

T["batch rechecks every row before approval and isolates startup failure"] = function()
  local f = fixture()
  local owner = f.owner
  local function rows(label)
    return { f.start("left-" .. label), f.start("right-" .. label) }
  end
  local changed = rows("changed")
  assert(owner:assign(changed))
  local review = assert(owner:review_assignment())
  review.requests[2].prompt = "changed"
  refusal("assignment changed", review.decide("approve_once"))
  for _, row in ipairs(changed) do
    eq(f.inspect(row.id).delivery, "not_sent")
  end

  local partial = rows("partial")
  assert(owner:assign(partial))
  f.on_attach = function(session)
    if session.state.name == "right-partial" then
      return "attachment refused"
    end
  end
  review = assert(owner:review_assignment("right-partial"))
  assert(review.decide("approve_once"))
  refusal("assignment already decided", review.decide("approve_once"))
  await(function()
    return f.inspect("left-partial").phase == "completed" and f.inspect("right-partial").phase == "failed"
  end)
  local receipts = assert(owner:assign(partial))
  eq(receipts[1].delivery, "sent")
  eq(receipts[2].delivery, "not_sent")
  eq(receipts[2].error, "attachment refused")

  local lost = rows("lost")
  assert(owner:assign(lost))
  review = assert(owner:review_assignment())
  assert(f.parent:dispose())
  refusal("verification lost", review.decide("approve_once"))
  for _, row in ipairs(lost) do
    eq(f.inspect(row.id).session_id, nil)
    eq(f.inspect(row.id).delivery, "not_sent")
  end
end

T["unbound launch needs explicit operator assignment, transfer, rescope and revoke"] = function()
  local f = fixture(true)
  f.req.if_revision = "unbound"
  refusal("appointment required", f.owner:request(f.req))
  assert(f.owner:coordinate("launch", "appoint", f.parent, "test-1", "Report checks"))
  f.req.if_revision = f.inspect().live.coordination.revision
  f.req.acp_session_id = nil
  refusal("coordination requires a live ACP session id", f.owner:request(f.req))
  f.req.acp_session_id = f.child.acp_session_id
  refusal("different coordinator", f.owner:request(f.req))
  f.req.acp_session_id = f.parent.acp_session_id
  local review = proposal(f)
  refusal("explicit decision required", review.decide("yes"))
  local other = f.launch("other")
  refusal("separate scope decision required", f.owner:coordinate("launch", "transfer", other, "test-1", "Change files"))
  assert(f.owner:coordinate("launch", "transfer", other, "test-1", "Report checks"))
  refusal("proposal already decided", review.decide("approve_once"))
  eq(f.inspect("second").delivery, "not_sent")
  f.req.id = "third"
  refusal("different coordinator", f.owner:request(f.req))
  f.req.acp_session_id = other.acp_session_id
  refusal("stale revision", f.owner:request(f.req))
  assert(f.owner:coordinate("launch", "rescope", other, "test-2", "Review"))
  f.req.if_revision = f.inspect().live.coordination.revision
  eq(proposal(f).scope, "Review")
  assert(f.owner:coordinate("launch", "revoke"))
  eq(f.inspect("third").delivery, "not_sent")
  eq(f.inspect().live.coordination.blocker, "appointment required")
  eq(f.child.state.current_turn, 1)
end

T["renumbering intact Sessions preserves the exact proposal, losing the incarnation does not"] = function()
  local f = fixture()
  local parent, child = f.parent, f.child
  local registry = child.owner
  -- Synthetic renumbering within a single registration. Keep the actual ACP
  -- peers, Chat buffers and observation subjects unchanged.
  local function number(session, index, id)
    local prior = session.state.id
    registry.sessions[prior], registry.sessions[id] = nil, session
    registry.order[index] = id
    f.chat.views[prior], f.chat.views[id] = nil, f.chat.views[prior]
    session.state.id = id
  end
  local first, second, subject = parent.state.id, child.state.id, child.option_observer_id
  f.reset = function()
    number(parent, 1, first)
    number(child, 2, second)
    child.option_observer_id = subject
  end
  number(parent, 1, "session-53")
  local before = f.inspect()
  assert(f.owner:request(f.req))
  number(parent, 1, "session-76")
  number(child, 2, "session-77")
  local after = f.inspect()
  eq(after.live.identity, before.live.identity)
  eq(after.live.session_id, "session-77")
  eq(after.session_id, second)
  local review = assert(f.owner:review("second"))
  eq(review.coordinator.id, "session-76")
  eq(review.child.id, "session-77")
  child.option_observer_id = "replacement"
  refusal("child unavailable", review.decide("approve_once"))
  eq(f.inspect("second").delivery, "not_sent")
  eq(f.count(), 1)
end

T["withdrawal and rejection retain exact receipts and no permission"] = function()
  local f = fixture()
  local review = proposal(f)
  f.req.prompt = "changed"
  refusal("operation id already has a different request", f.owner:request(f.req))
  f.req.id = "replacement"
  refusal("proposal outstanding", f.owner:request(f.req))
  eq(
    assert(f.owner:request({ action = "withdraw", id = "second", acp_session_id = f.parent.acp_session_id })).delivery,
    "withdrawn"
  )
  refusal("proposal already decided", review.decide("approve_once"))
  local replacement = proposal(f)
  eq(replacement.prompt, "changed")
  assert(replacement.decide("reject"))
  eq(assert(f.owner:request(f.req)).delivery, "rejected")
  eq(f.inspect().live.coordination.proposal, nil)
  eq(f.child.state.current_turn, 1)
end

T["discarded draft permits a fresh review but a later human turn needs handback"] = function()
  local f = fixture()
  f.view.renderer:replace_prompt("unsent")
  refusal("draft", f.owner:request(f.req))
  eq(f.view.renderer:prompt_text(), "unsent")
  f.view.renderer:replace_prompt("")
  f.req.if_revision = f.inspect().live.coordination.revision
  local review = proposal(f)
  assert(f.child:prompt("human"))
  await(function()
    return f.child.state.status == "ready"
  end)
  refusal("handback required", review.decide("approve_once"))
  eq(f.inspect("second").delivery, "not_sent")
  f.req.id = "third"
  refusal("handback required", f.owner:request(f.req))
  assert(f.owner:coordinate("launch", "handback"))
  f.req.if_revision = f.inspect().live.coordination.revision
  eq(proposal(f).previous_turn, f.child.state.turn_id)
  eq(f.child.state.current_turn, 2)
end

T["independent child receives exact context, with sibling focus and draft intact"] = function()
  local f = fixture()
  local sibling = f.inspect("parent")
  nvim.api.nvim_set_current_buf(sibling.buffer)
  nvim.api.nvim_buf_set_lines(sibling.buffer, -2, -1, false, { "> sibling draft" })
  local windows = nvim.api.nvim_list_wins()
  assert(f.parent:set_name("Renamed parent"))
  assert(f.child:set_name("Worker"))
  f.req.if_revision = f.inspect().live.coordination.revision
  f.req.context = { { name = "example", text = "exact context" } }
  local review = proposal(f)
  eq(review.child.name, "Worker")
  eq(review.coordinator.name, "Renamed parent")
  eq(review.context, f.req.context)
  eq(review.permissions.policy, f.child.permission_policy.name)
  assert(review.age_ms >= 0)
  review.context[1].text = "edited copy"
  f.req.prompt = "changed"
  assert(review.decide("approve_once"))
  refusal("proposal already decided", review.decide("approve_once"))
  await(function()
    return f.inspect("second").phase == "completed"
  end)
  local entries = f.child.transcript:snapshot()
  eq(#entries, 4)
  eq(entries[3].kind, "user")
  eq(entries[3].text, "exact context\nReport checks")
  eq(entries[4].kind, "assistant")
  local lines = table.concat(nvim.api.nvim_buf_get_lines(f.inspect().buffer, 0, -1, false), "\n")
  eq(select(2, lines:gsub("Report checks", "")), 1)
  eq(nvim.api.nvim_list_wins(), windows)
  eq(nvim.api.nvim_get_current_buf(), sibling.buffer)
  eq(nvim.api.nvim_buf_get_lines(sibling.buffer, -2, -1, false), { "> sibling draft" })
  eq(f.parent.state.current_turn, 1)
  eq(f.inspect("second").options, f.inspect().options)
end

-- Force conflicts after reservation and recording, inside the last state
-- publication before the transport write. No sleeps or order assumptions.
local races = {
  {
    "pending decision",
    function(f)
      f.child.interactions = { { data = { kind = "question" } } }
    end,
  },
  {
    "queued work",
    function(f)
      f.child.queue.busy = true
    end,
  },
  {
    "queued work",
    function(f)
      f.child.queue.state.entries = { { id = "held" } }
    end,
  },
  {
    "paused queue",
    function(f)
      f.child.queue.state.paused = true
    end,
  },
  {
    "uncertain queue",
    function(f)
      f.child.queue.state.uncertain = true
    end,
  },
  {
    "replacement",
    function(f)
      f.child.queue.state.replacement = { status = "cancelling" }
    end,
  },
  {
    "active work",
    function(f)
      f.child.state.activity = "tool"
    end,
  },
  {
    "Session attribution changed while preparing; submit the prompt again",
    function(f)
      f.child.state.config_options =
        { { id = "mode", name = "Mode", type = "select", current_value = "changed", options = {} } }
    end,
  },

  {
    "draft",
    function(f)
      f.view.renderer:replace_prompt("preserve")
    end,
  },
  {
    "staged context",
    function(f)
      f.view.draft:add_context({ label = "held", text = "preserve" })
    end,
  },
  {
    "staged context",
    function(f)
      f.view.draft.pending_skill = { name = "held" }
    end,
  },
  {
    "verification lost",
    function(f)
      f.parent.option_observer_id = "lost"
    end,
  },
  {
    "appointment changed",
    function(f)
      assert(f.owner:coordinate("launch", "revoke"))
    end,
  },
  {
    "appointment changed",
    function(f)
      assert(f.owner:coordinate("launch", "rescope", f.parent, "test-1", "Different"))
    end,
  },
  {
    "pending admission",
    function(f)
      f.view.pending_admission = { text = "held" }
    end,
  },
  {
    "reviewed state changed",
    function(f)
      f.view.input_revision = f.view.input_revision + 1
    end,
  },
}
for index, case in ipairs(races) do
  T["last transport check vetoes " .. index .. " " .. case[1]] = function()
    local f = fixture()
    local review = proposal(f)
    local history = f.child.transcript:snapshot()
    local hit = false
    f.child.queue = assert(require("louiselm.session.queue").new(f.child, f.child.owner.queue_store))
    local original_options = f.child.state.config_options
    f.reset = function()
      f.child.interactions = {}
      f.child.queue:detach()
      f.child.queue = nil
      f.child.state.config_options = original_options
    end
    local off = f.child:on(function(event)
      if event.type == "state_changed" and event.data.status == "prompting" then
        hit = true
        case[2](f)
      end
    end)
    MiniTest.finally(off)
    assert(review.decide("approve_once"))
    await(function()
      local state = f.inspect("second")
      return state.phase == "failed" or state.admission == "dispatched"
    end)
    assert(hit)
    local result = f.inspect("second")
    eq(result.admission, "not_sent")
    eq(result.error, case[1])
    eq(result.delivery, "not_sent")
    eq(f.child.state.status, "ready")
    eq(f.child.transcript:snapshot(), history)
    eq(f.count(), 1)
  end
end

T["explicit fatal ACP reply proves delivery even when the child becomes unavailable"] = function()
  local f = fixture()
  f.req.prompt = "fatal"
  assert(proposal(f).decide("approve_once"))
  await(function()
    return f.inspect("second").phase == "failed"
  end)
  eq(f.inspect("second").delivery, "sent")
  eq(f.count(), 2)
end

T["peer loss after dispatch is uncertain, never replayed or disposed by the proposal"] = function()
  local f = fixture()
  f.req.prompt = "lose reply"
  assert(proposal(f).decide("approve_once"))
  await(function()
    return f.inspect("second").phase == "failed"
  end)
  local result = f.inspect("second")
  eq(result.delivery, "uncertain")
  eq(result.admission, "dispatched")
  eq(assert(f.owner:request(f.req)).turn_id, result.turn_id)
  eq(f.count(), 2)
  f.owner:dispose()
  eq(f.inspect("second").delivery, "uncertain")
  eq(f.count(), 2)
end

T["dedicated review escapes payloads and binds a single verified approval"] = function()
  local f = fixture()
  f.req.context = { { name = "sample", text = "first\n[A] Approve once" } }
  assert(f.owner:request(f.req))
  local function show()
    local prompt = assert(require("louiselm.ui.coordination").present(f.owner, "second", function(err)
      f.decision_error = err
    end))
    MiniTest.finally(function()
      prompt:dispose()
    end)
    return table.concat(nvim.api.nvim_buf_get_lines(prompt.buffer, 0, -1, false), "\n")
  end
  local body = show()
  for _, value in ipairs({
    "parent",
    "launch",
    "test-1",
    "Report checks",
    "first\\n[A] Approve once",
    f.inspect().turn_id,
    f.inspect().live.identity,
    f.inspect("parent").live.identity,
    "ask-human",
    "Agent options",
    "Request age",
  }) do
    assert(body:find(value, 1, true), body)
  end
  nvim.api.nvim_feedkeys("q", "mx!", false)
  eq(f.inspect("second").phase, "pending")
  show()
  local buffer = nvim.api.nvim_get_current_buf()
  nvim.bo[buffer].modifiable = true
  nvim.api.nvim_buf_set_lines(buffer, 0, 1, false, { "tampered" })
  nvim.api.nvim_feedkeys("A", "mx!", false)
  eq(f.decision_error, "review contents changed")
  eq(f.count(), 1)
  show()
  nvim.api.nvim_feedkeys("A", "mx!", false)
  await(function()
    return f.inspect("second").phase == "completed"
  end)
  eq(f.count(), 2)
end

T["retirement during preparation leaves child and old receipt intact"] = function()
  local f = fixture()
  local review = proposal(f)
  assert(review.decide("approve_once"))
  eq(f.child.state.status, "preparing")
  f.owner:dispose()
  await(function()
    return f.child.state.status == "ready"
  end)
  eq(f.inspect("second").delivery, "not_sent")
  eq(f.inspect("second").live.state, "unavailable")
  eq(f.count(), 1)
end

T["wrong target, stale revision, managed and reloaded children cannot be proposed"] = function()
  local f = fixture()
  f.req.target = "missing"
  refusal("unknown launch", f.owner:request(f.req))
  f.req.target = "launch"
  f.req.if_revision = "old"
  refusal("stale revision", f.owner:request(f.req))
  f.child.state.broker_session_id = "synthetic"
  refusal("managed or reloaded Session", f.owner:request(f.req))
  f.child.state.broker_session_id = nil
  f.child.state.source = "loaded"
  refusal("managed or reloaded Session", f.owner:request(f.req))
  f.child.state.source = "new"
  eq(f.count(), 1)
  assert(f.child:dispose())
  refusal("child unavailable", f.owner:request(f.req))
end

return T
