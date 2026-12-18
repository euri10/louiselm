local MiniTest = require("mini.test")
local Session = require("louiselm.session")
local Protocol = require("louiselm.acp.protocol")
local Qualification = require("louiselm.routing.qualification")

---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local api, directory, process, original_system, approval
local observed_decision, helper

local function wait_for(predicate)
  assert(nvim.wait(6000, predicate, 10), "routing submission did not settle")
end

-- Advertised option/response shape follows the sanitized Codex observations in
-- option_recording_spec.lua. Candidate values and interleavings are synthetic.
local function options(model, effort)
  return {
    {
      id = "model",
      name = "Model",
      type = "select",
      category = "model",
      currentValue = model or "large",
      options = { { value = "large", name = "Large" }, { value = "small", name = "Small" } },
    },
    {
      id = "effort",
      name = "Effort",
      type = "select",
      category = "thought_level",
      currentValue = effort or "high",
      options = { { value = "high", name = "High" }, { value = "low", name = "Low" } },
    },
  }
end

local function deliver(peer, frame)
  local timer = assert(nvim.uv.new_timer())
  local delivered = false
  timer:start(0, 0, function()
    timer:close()
    assert(nvim.in_fast_event())
    if frame.id then
      peer.responses[frame.id] = true
    end
    peer.options.stdout(nil, assert(Protocol.encode(frame)) .. "\n")
    delivered = true
  end)
  wait_for(function()
    return delivered
  end)
end

local function respond(id, result)
  deliver(process, Protocol.response(id, result))
end

local function report()
  return {
    version = 1,
    id = "comparison",
    policy_revision = "policy-1",
    workload = { kind = "main", id = "implementation" },
    baseline = {
      agent = "agent",
      provider = "OpenAI",
      model = "large",
      model_option_id = "model",
      options = { model = "large", effort = "high" },
    },
    candidate = {
      agent = "agent",
      provider = "OpenAI",
      model = "small",
      model_option_id = "model",
      options = { model = "small", effort = "low" },
    },
    fixtures = {
      {
        id = "task",
        source = "selected fixture",
        digest = "sha256:" .. string.rep("a", 64),
        checks = { { id = "result", baseline = "pass", candidate = "pass" } },
        human_review_required = false,
      },
    },
  }
end

local function decide(action, selected, economics)
  local done, error_message
  approval:decide({ action = action, report = selected or report(), economics = economics }, function(result, err)
    error_message, done = err, result ~= nil or err ~= nil
  end)
  wait_for(function()
    return done
  end)
  assert(error_message == nil, error_message)
end

local function start(qualified, classifier, reader)
  approval = assert(Qualification.new(directory .. "/qualifications.json"))
  if qualified then
    local economics = {
      { route = "baseline", kind = "estimated", metric = "api_cost", value = 1, unit = "USD", provenance = "operator" },
      {
        route = "candidate",
        kind = "estimated",
        metric = "api_cost",
        value = 0.25,
        unit = "USD",
        provenance = "operator",
      },
    }
    decide("approve", nil, economics)
    if reader then
      local comparison = report()
      comparison.id = "reader-comparison"
      comparison.workload.kind = "reader"
      comparison.candidate = reader.candidate
      decide("approve", comparison, economics)
    end
  end
  local registry, errors = Session.new({
    helper = { command = "routing-test-helper", provider = "Other" },
    agent = {
      command = "routing-test-agent",
      provider = "OpenAI",
      reader = reader,
      auto = {
        model = "large",
        effort = "high",
        classifier = classifier,
        rules = { implementation = { model = "small", effort = "low", policy_revision = "policy-1" } },
      },
    },
  }, nil, { usage_directory = directory, qualification_path = directory .. "/qualifications.json" })
  api = assert(registry, nvim.inspect(errors))
  local owned_api = api
  MiniTest.finally(function()
    local disposed, disposal_error
    assert(owned_api:dispose(function(ok, err)
      disposed, disposal_error = ok, err
    end))
    wait_for(function()
      return disposed ~= nil
    end)
    assert(disposed, disposal_error)
    local done
    owned_api:flush_recording(function()
      done = true
    end)
    wait_for(function()
      return done
    end)
  end)
  local session = assert(api:create_session("agent"))
  session:on(function(event)
    if event.type == "admission_decided" then
      observed_decision = event.data
    end
  end)
  local capabilities = { loadSession = true }
  if reader then
    capabilities._meta = { [require("louiselm.session.bulk_read").key] = { version = 3 } }
  end
  respond(1, { protocolVersion = 1, agentCapabilities = capabilities })
  respond(2, { sessionId = "routing-session", configOptions = options() })
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  return session
end

local function latest(method)
  local arrived = nvim.wait(6000, function()
    local request = process.writes[#process.writes]
    return request.method == method and not process.responses[request.id]
  end, 10)
  local session = assert(api:get_session(api:list_sessions()[1]))
  assert(
    arrived,
    nvim.inspect({
      waiting_for = method,
      last_method = process.writes[#process.writes].method,
      status = session:inspect().status,
      recording_error = session:inspect().recording_error,
      decision = observed_decision,
    })
  )
  return process.writes[#process.writes]
end

local function query(sql)
  local done
  api:flush_recording(function(err)
    assert(err == nil, err and err.message)
    done = true
  end)
  wait_for(function()
    return done
  end)
  local result = original_system(
    { "sqlite3", "-cmd", ".timeout 6000", "-json", directory .. "/turns.sqlite3", sql },
    { text = true }
  ):wait()
  assert(result.code == 0, result.stderr)
  return result.stdout == "" and {} or nvim.json.decode(result.stdout)
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      directory = nvim.fn.tempname()
      original_system = nvim.system
      local system = original_system
      rawset(nvim, "system", function(command, opts, on_exit)
        if command[1] ~= "routing-test-agent" and command[1] ~= "routing-test-helper" then
          return system(command, opts, on_exit)
        end
        local peer = { options = opts, writes = {}, responses = {}, closed = false, on_exit = on_exit }
        if command[1] == "routing-test-helper" then
          assert(helper == nil, "second classifier attempt")
          helper = peer
        else
          process = peer
        end
        return {
          write = function(_, data)
            if data ~= nil then
              local frame = assert(Protocol.decode(data:sub(1, -2)))
              if frame.method == "session/cancel" and peer.reject_cancel then
                error("fixture cancellation write failed")
              end
              peer.writes[#peer.writes + 1] = frame
            end
          end,
          kill = function()
            peer.closed = true
          end,
          is_closing = function()
            return peer.closed
          end,
        }
      end)
    end,
    post_case = function()
      rawset(nvim, "system", original_system)
      nvim.fn.delete(directory, "rf")
      api, process, approval, helper, observed_decision = nil, nil, nil, nil, nil
    end,
  },
})

T["approved selection reaches real admission and immutable turn attribution"] = function()
  local session = start(true)
  local decision
  session:on(function(event)
    if event.type == "admission_decided" then
      assert(not nvim.in_fast_event())
      decision = event.data
    end
  end)
  local metadata = { workload = "implementation" }
  local id = assert(session:prompt("never a decision payload", nil, metadata))
  metadata.workload = "changed after invocation"
  local request = latest("session/set_config_option")
  MiniTest.expect.equality(request.params.value, "small")
  respond(request.id, { configOptions = options("small", "high") })
  request = latest("session/set_config_option")
  MiniTest.expect.equality(request.params.value, "low")
  respond(request.id, { configOptions = options("small", "low") })
  request = latest("session/prompt")
  respond(request.id, { stopReason = "end_turn" })
  local saved = nvim.json.decode(query("SELECT data FROM admission_events WHERE phase='decision'")[1].data)
  MiniTest.expect.equality(decision.reason, "qualified")
  MiniTest.expect.equality(saved.selection.baseline, { model = "large", effort = "high" })
  MiniTest.expect.equality(saved.selection.workload.id, "implementation")
  MiniTest.expect.equality(saved.selection.qualification.report_id, "comparison")
  MiniTest.expect.equality(saved.selection.economic_basis[1].kind, "estimated")
  MiniTest.expect.equality(saved.selection.economic_basis[2].route, "candidate")
  assert(not nvim.json.encode(saved):find("never a decision payload", 1, true))
  local turn = query("SELECT id,options FROM turns")[1]
  MiniTest.expect.equality(turn.id, id)
  MiniTest.expect.equality(nvim.json.decode(turn.options), { model = "small", effort = "low" })
end

T["uncertainty and missing approvals dispatch the baseline with a recorded reason"] = function()
  local session = start(false)
  assert(session:prompt("small cheap implementation prose is not metadata", nil, { workload = "implementation" }))
  local request = latest("session/prompt")
  respond(request.id, { stopReason = "end_turn" })
  local saved = nvim.json.decode(query("SELECT data FROM admission_events WHERE phase='decision'")[1].data)
  MiniTest.expect.equality(saved.requested, { model = "large", effort = "high" })
  MiniTest.expect.equality(saved.selection.fallback_reason, "unqualified")
  assert(session:prompt("unknown phase"))
  request = latest("session/prompt")
  respond(request.id, { stopReason = "end_turn" })
  local rows = query("SELECT data FROM admission_events WHERE phase='decision'")
  MiniTest.expect.equality(nvim.json.decode(rows[2].data).selection.fallback_reason, "workload_unknown")
end

T["distinct queued instructions use current approval and dispatch frozen Skill context once"] = function()
  local original_select = nvim.ui.select
  nvim.ui.select = function(_, _, callback)
    nvim.schedule(function()
      callback(nil)
    end)
  end
  MiniTest.finally(function()
    nvim.ui.select = original_select
  end)
  local session = start(true)
  assert(session:prompt("first turn"))
  local active = latest("session/prompt")
  local Chat = require("louiselm.ui.chat")
  local chat = assert(Chat.new(api))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  local view = chat.views[session:inspect().id]
  view.draft:select_skill({
    name = "implementation",
    description = "Implement",
    explicit_only = false,
    path = "/not-read/SKILL.md",
    content = "selected Skill body",
  }, false)
  view.renderer:replace_prompt(view.draft.context_prefix)
  assert(chat:submit("first queued text"))
  wait_for(function()
    return #session:queue_inspect().entries == 1
  end)
  assert(chat:submit("latest text"))
  wait_for(function()
    return #session:queue_inspect().entries == 2
  end)
  decide("reject")
  respond(active.id, { stopReason = "end_turn" })
  wait_for(function()
    return #process.writes >= 4 and view.pending_admission == nil
  end)
  local request = process.writes[#process.writes]
  MiniTest.expect.equality(request.method, "session/prompt")
  MiniTest.expect.equality(request.params.prompt, {
    { type = "text", text = "selected Skill body" },
    { type = "text", text = "first queued text" },
  })
  MiniTest.expect.equality(observed_decision.selection.fallback_reason, "unqualified")
  MiniTest.expect.equality(observed_decision.requested, { model = "large", effort = "high" })
  MiniTest.expect.equality(view.renderer:prompt_text(), "")
  MiniTest.expect.equality(view.draft.contexts, {})
  respond(request.id, { stopReason = "end_turn" })
  wait_for(function()
    local last = process.writes[#process.writes]
    return last.method == "session/prompt" and last.id ~= request.id
  end)
  request = process.writes[#process.writes]
  MiniTest.expect.equality(request.params.prompt, { { type = "text", text = "latest text" } })
  respond(request.id, { stopReason = "end_turn" })
  local count = 0
  for _, write in ipairs(process.writes) do
    if write.method == "session/prompt" then
      count = count + 1
    end
  end
  MiniTest.expect.equality(count, 3)
end

T["revoked approval during option preparation cannot dispatch the candidate"] = function()
  local session = start(true)
  local error_message
  assert(session:prompt("retained by caller", function(_, err)
    error_message = err
  end, { workload = "implementation" }))
  local request = latest("session/set_config_option")
  respond(request.id, { configOptions = options("small", "high") })
  request = latest("session/set_config_option")
  decide("reject")
  respond(request.id, { configOptions = options("small", "low") })
  wait_for(function()
    return error_message ~= nil
  end)
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(process.writes[#process.writes].method, "session/set_config_option")
  MiniTest.expect.equality(#query("SELECT id FROM turns"), 0)
  MiniTest.expect.equality(
    nvim.json.decode(query("SELECT data FROM admission_events WHERE phase='settlement'")[1].data).reason,
    "selection_changed"
  )
end

T["manual pair wins over a matching qualification"] = function()
  local session = start(true)
  assert(session:set_auto(false))
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  assert(session:prompt("manual", nil, { workload = "implementation" }))
  local request = latest("session/prompt")
  respond(request.id, { stopReason = "end_turn" })
  MiniTest.expect.equality(
    nvim.json.decode(query("SELECT options FROM turns")[1].options),
    { model = "large", effort = "high" }
  )
  local rows = query("SELECT phase,data FROM admission_events ORDER BY phase")
  MiniTest.expect.equality(#rows, 2)
  MiniTest.expect.equality(nvim.json.decode(rows[1].data).origin, "manual")
  MiniTest.expect.equality(nvim.json.decode(rows[1].data).selection, nil)
  MiniTest.expect.equality(nvim.json.decode(rows[2].data).result, "dispatched")
end

T["approval is rechecked after durable preparation and before the ACP write"] = function()
  local session = start(true)
  local changed, error_message
  session:on(function(event)
    if event.type == "state_changed" and event.data.status == "preparing" and not changed then
      changed = true
      decide("reject")
    end
  end)
  assert(session:prompt("not sent", function(_, err)
    error_message = err
  end, { workload = "implementation" }))
  local request = latest("session/set_config_option")
  respond(request.id, { configOptions = options("small", "high") })
  request = latest("session/set_config_option")
  respond(request.id, { configOptions = options("small", "low") })
  wait_for(function()
    return error_message ~= nil
  end)
  MiniTest.expect.equality(changed, true)
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(process.writes[#process.writes].method, "session/set_config_option")
  local saved = nvim.json.decode(query("SELECT data FROM admission_events WHERE phase='settlement'")[1].data)
  MiniTest.expect.equality(saved.reason, "selection_changed")
  MiniTest.expect.equality(saved.result, "not_sent")
end

T["Agent activity arriving during final approval validation prevents the ACP write"] = function()
  local session = start(true)
  local error_message
  session:on(function(event)
    if event.type == "state_changed" and event.data.status == "prompting" then
      local message = assert(Protocol.notification("session/update", {
        sessionId = "routing-session",
        update = {
          sessionUpdate = "session_info_update",
          _meta = { ["io.github.euri10.louiselm.sessionActivity"] = { version = 1, state = "running" } },
        },
      }))
      process.options.stdout(nil, assert(Protocol.encode(message)) .. "\n")
    end
  end)
  assert(session:prompt("not sent", function(_, err)
    error_message = err
  end, { workload = "implementation" }))
  local request = latest("session/set_config_option")
  respond(request.id, { configOptions = options("small", "high") })
  request = latest("session/set_config_option")
  respond(request.id, { configOptions = options("small", "low") })
  wait_for(function()
    return error_message ~= nil
  end)
  MiniTest.expect.equality(session:inspect().status, "running")
  MiniTest.expect.equality(process.writes[#process.writes].method, "session/set_config_option")
end

local function finish_before_lookup(dispose)
  local session = start(true)
  local callbacks = 0
  local sent = #process.writes
  local id = assert(session:prompt("retained", function()
    callbacks = callbacks + 1
  end, { workload = "implementation", parent_turn_id = "parent-not-dispatched" }))
  if dispose then
    assert(session:dispose())
  else
    assert(session:cancel())
  end
  local rows = query("SELECT phase,data FROM admission_events ORDER BY phase")
  MiniTest.expect.equality(#rows, 2)
  MiniTest.expect.equality(nvim.json.decode(rows[1].data).parent_turn_id, "parent-not-dispatched")
  MiniTest.expect.equality(nvim.json.decode(rows[1].data).selection.fallback_reason, "selection_incomplete")
  MiniTest.expect.equality(nvim.json.decode(rows[2].data).result, "cancelled")
  MiniTest.expect.equality(query("SELECT turn_id FROM admission_events")[1].turn_id, id)
  MiniTest.expect.equality(#process.writes, sent)
  MiniTest.expect.equality(callbacks, dispose and 0 or 1)
end

T["cancellation before lookup preserves ancestry and rejects late selection"] = function()
  finish_before_lookup(false)
end

T["Disposal before lookup preserves ancestry and rejects late selection"] = function()
  finish_before_lookup(true)
end

T["an older matching approval remains eligible at the current global revision"] = function()
  local session = start(true)
  local other = report()
  other.id, other.workload = "other-comparison", { kind = "reader", id = "reader" }
  decide("approve", other)
  assert(session:prompt("qualified", nil, { workload = "implementation" }))
  local request = latest("session/set_config_option")
  respond(request.id, { configOptions = options("small", "high") })
  request = latest("session/set_config_option")
  respond(request.id, { configOptions = options("small", "low") })
  request = latest("session/prompt")
  respond(request.id, { stopReason = "end_turn" })
  local saved = nvim.json.decode(query("SELECT data FROM admission_events WHERE phase='decision'")[1].data)
  MiniTest.expect.equality(saved.selection.qualification.revision, 1)
  MiniTest.expect.equality(saved.selection.qualification.approval_revision, 2)
end

local function candidate_prompt(session, callback)
  local id = assert(session:prompt("original mutating request", callback, { workload = "implementation" }))
  local request = latest("session/set_config_option")
  respond(request.id, { configOptions = options("small", "high") })
  request = latest("session/set_config_option")
  respond(request.id, { configOptions = options("small", "low") })
  return id, latest("session/prompt")
end

-- Terminal shape is from option-independent api_spec.lua's AIR/Codex failure
-- fixture. These routing interleavings and the mutating effect are synthetic.
local function failed_result()
  return {
    stopReason = "end_turn",
    _meta = {
      jetbrains = {
        air = {
          version = 1,
          sessionFailure = {
            id = "turn:error",
            revision = 1,
            severity = "error",
            title = "Capacity unavailable",
          },
        },
      },
    },
  }
end

local function baseline_prompt()
  local request = latest("session/set_config_option")
  MiniTest.expect.equality(request.params.value, "large")
  respond(request.id, { configOptions = options("large", "low") })
  request = latest("session/set_config_option")
  MiniTest.expect.equality(request.params.value, "high")
  respond(request.id, { configOptions = options() })
  return latest("session/prompt")
end

for _, storage_error in ipairs({ "permissions", "locked" }) do
  for _, outcome in ipairs({ "failed", "completed" }) do
    T[storage_error .. " recording preserves the Agent's " .. outcome .. " terminal result"] = function()
      local restore_storage
      -- Finally runs in registration order; restore storage before API disposal.
      MiniTest.finally(function()
        if restore_storage then
          restore_storage()
        end
      end)
      local session = start(true)
      local completions, completion = 0, nil
      local function completed(result, err)
        completions = completions + 1
        completion = { result = result, error = err }
      end
      local turn_id, request = candidate_prompt(session, outcome == "failed" and completed or nil)
      if outcome == "completed" then
        respond(request.id, failed_result())
        turn_id = assert(session:prompt("explicit continuation", completed, { workload = "implementation" }))
        request = baseline_prompt()
      end
      -- Synchronize all dispatch writes before making the real store unavailable.
      query("SELECT id FROM turns")
      local errors, terminal = {}, {}
      session:on(function(event)
        if event.type == "recording_changed" then
          assert(not nvim.in_fast_event())
        elseif event.type == "error" then
          errors[#errors + 1] = event.data.message
        elseif event.type == "turn_done" then
          terminal[#terminal + 1] = event.data
        end
      end)
      if storage_error == "permissions" then
        restore_storage = function()
          assert(nvim.uv.fs_chmod(directory, 448))
        end
        assert(nvim.uv.fs_chmod(directory, 320))
      else
        local held, exited = false, false
        local locker = original_system({ "sqlite3", directory .. "/turns.sqlite3" }, {
          stdin = true,
          stdout = function(_, data)
            if data and data:find("held", 1, true) then
              held = true
            end
          end,
        }, function()
          exited = true
        end)
        restore_storage = function()
          if not exited then
            locker:kill(9)
            locker:wait()
          end
        end
        locker:write("BEGIN IMMEDIATE;\nSELECT 'held';\n")
        wait_for(function()
          return held
        end)
      end
      local result = outcome == "failed" and failed_result() or { stopReason = "end_turn", usage = { totalTokens = 7 } }
      respond(request.id, result)
      local recording_failure
      api:flush_recording(function(err)
        recording_failure = assert(err)
      end)
      wait_for(function()
        return recording_failure ~= nil
      end)
      MiniTest.expect.equality(recording_failure.code, storage_error)
      MiniTest.expect.equality(completions, 1)
      MiniTest.expect.equality(
        completion,
        outcome == "failed" and { error = "Capacity unavailable" } or { result = result }
      )
      MiniTest.expect.equality(session:inspect().status, "ready")
      MiniTest.expect.equality(process.closed, false)
      MiniTest.expect.equality(errors, outcome == "failed" and { "Capacity unavailable" } or {})
      MiniTest.expect.equality(terminal, outcome == "completed" and { result } or {})
      MiniTest.expect.equality(session:inspect().recording_error.code, storage_error)
      MiniTest.expect.equality(session:inspect().recording_pending, true)
      local sent, rejected = #process.writes, false
      assert(session:prompt("must await durability", function(_, err)
        assert(err == recording_failure.message, err)
        rejected = true
      end))
      wait_for(function()
        return rejected
      end)
      MiniTest.expect.equality(#process.writes, sent)
      restore_storage()
      restore_storage = nil
      local rows = query("SELECT turn_id,data FROM turn_events WHERE kind='outcome' AND turn_id='" .. turn_id .. "'")
      MiniTest.expect.equality(#rows, 1)
      MiniTest.expect.equality(nvim.json.decode(rows[1].data), {
        outcome = outcome,
        peer_response = true,
        usage = outcome == "completed" and { total_tokens = 7 } or nil,
      })
      local saved = nvim.json.decode(query("SELECT preference FROM routing_preferences")[1].preference)
      MiniTest.expect.equality(
        saved.recovery,
        outcome == "failed" and { turn_id = turn_id, reason = "turn_failed" } or nil
      )
      MiniTest.expect.equality(session:inspect().recording_error, nil)
      MiniTest.expect.equality(completions, 1)
    end
  end
end

T["failed economical turn preserves one mutating effect and confirms baseline for explicit continuation"] = function()
  local session = start(true)
  local failed_id, request = candidate_prompt(session)
  local effects = 0
  local effect_timer = assert(nvim.uv.new_timer())
  MiniTest.finally(function()
    effect_timer:close()
  end)
  effect_timer:start(0, 0, function()
    effects = effects + 1
    assert(nvim.uv.fs_mkdir(directory .. "/mutated-once", 448))
    local message = assert(Protocol.notification("session/update", {
      sessionId = "routing-session",
      update = {
        sessionUpdate = "tool_call",
        toolCallId = "mutation",
        title = "Mutating fixture",
        status = "completed",
      },
    }))
    process.options.stdout(nil, assert(Protocol.encode(message)) .. "\n")
  end)
  wait_for(function()
    return effects == 1
  end)
  local sent = #process.writes
  respond(request.id, failed_result())
  respond(request.id, failed_result())
  MiniTest.expect.equality(#process.writes, sent)
  MiniTest.expect.equality(session:inspect().routing_recovery, { turn_id = failed_id, reason = "turn_failed" })
  local saved = nvim.json.decode(query("SELECT preference FROM routing_preferences")[1].preference)
  MiniTest.expect.equality(saved.recovery, session:inspect().routing_recovery)
  local continuation = assert(session:prompt("continue from actual changes", nil, { workload = "implementation" }))
  request = baseline_prompt()
  MiniTest.expect.equality(request.params.prompt, { { type = "text", text = "continue from actual changes" } })
  respond(request.id, { stopReason = "end_turn" })
  MiniTest.expect.equality(effects, 1)
  assert(nvim.uv.fs_stat(directory .. "/mutated-once"))
  MiniTest.expect.equality(session:inspect().routing_recovery, nil)
  local decision = nvim.json.decode(
    query("SELECT data FROM admission_events WHERE phase='decision' AND turn_id='" .. continuation .. "'")[1].data
  )
  MiniTest.expect.equality(decision.recovery, { turn_id = failed_id, reason = "turn_failed" })
  MiniTest.expect.equality(decision.selection.fallback_reason, "economical_failure")
  MiniTest.expect.equality(decision.requested, { model = "large", effort = "high" })
  MiniTest.expect.equality(
    query(
      "SELECT json_extract(data,'$.outcome') AS outcome FROM turn_events WHERE kind='outcome' AND turn_id='"
        .. failed_id
        .. "'"
    )[1].outcome,
    "failed"
  )
  -- Local failure never revokes the operator's approval.
  candidate_prompt(session)
end

T["post-failure manual pin wins and records the effective continuation pair"] = function()
  local session = start(true)
  local failed_id, request = candidate_prompt(session)
  respond(request.id, failed_result())
  assert(session:set_auto(false))
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  assert(session:prompt("pinned continuation", nil, { workload = "implementation" }))
  request = latest("session/prompt")
  MiniTest.expect.equality(observed_decision.origin, "manual")
  MiniTest.expect.equality(observed_decision.requested, { model = "small", effort = "low" })
  MiniTest.expect.equality(observed_decision.recovery, { turn_id = failed_id, reason = "turn_failed" })
  respond(request.id, { stopReason = "end_turn" })
end

T["a reviewed queued follow-up continues on baseline without replaying the failed request"] = function()
  local original_select = nvim.ui.select
  nvim.ui.select = function(_, _, callback)
    nvim.schedule(function()
      callback(nil)
    end)
  end
  MiniTest.finally(function()
    nvim.ui.select = original_select
  end)
  local session = start(true)
  local _, active = candidate_prompt(session)
  local chat = assert(require("louiselm.ui.chat").new(api))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(chat:submit("separately authorized follow-up"))
  wait_for(function()
    return #session:queue_inspect().entries == 1
  end)
  respond(active.id, failed_result())
  wait_for(function()
    return session:queue_inspect().paused and session:inspect().status == "ready"
  end)
  MiniTest.expect.equality(#process.writes, 5)
  local continued
  assert(session:queue_continue(session:queue_inspect().revision, function(ok, err)
    continued = { ok, err }
  end))
  wait_for(function()
    return continued ~= nil
  end)
  assert(continued[1], continued[2])
  local request = baseline_prompt()
  MiniTest.expect.equality(request.params.prompt, { { type = "text", text = "separately authorized follow-up" } })
  local view = chat.views[session:inspect().id]
  wait_for(function()
    return view.pending_admission == nil
  end)
  MiniTest.expect.equality(view.renderer:prompt_text(), "")
  local text = table.concat(nvim.api.nvim_buf_get_lines(view.renderer.buffer, 0, -1, false), "\n")
  assert(text:find("next authorized Auto submission uses baseline", 1, true), text)
  respond(request.id, { stopReason = "end_turn" })
  local count = 0
  for _, write in ipairs(process.writes) do
    if write.method == "session/prompt" then
      count = count + 1
    end
  end
  MiniTest.expect.equality(count, 2)
end

T["resume preserves economical failure recovery until a continuation completes"] = function()
  local session = start(true)
  local failed_id, request = candidate_prompt(session)
  respond(request.id, failed_result())
  assert(session:dispose())
  query("SELECT preference FROM routing_preferences")
  session = assert(api:load_session("agent", "routing-session"))
  respond(1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  respond(2, { configOptions = options("small", "low") })
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  MiniTest.expect.equality(session:inspect().routing_recovery, { turn_id = failed_id, reason = "turn_failed" })
  assert(session:prompt("resume actual work", nil, { workload = "implementation" }))
  request = baseline_prompt()
  respond(request.id, { stopReason = "end_turn" })
end

T["failure before dispatch selects baseline for the next explicit attempt"] = function()
  local session = start(true)
  local failed_id = assert(session:prompt("not dispatched", nil, { workload = "implementation" }))
  local request = latest("session/set_config_option")
  -- A valid peer response fails to confirm the requested economical Model.
  respond(request.id, { configOptions = options() })
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  MiniTest.expect.equality(session:inspect().routing_recovery, { turn_id = failed_id, reason = "not_sent" })
  MiniTest.expect.equality(query("SELECT COUNT(*) AS n FROM turns")[1].n, 0)
  assert(session:prompt("explicitly submitted", nil, { workload = "implementation" }))
  request = latest("session/prompt")
  MiniTest.expect.equality(observed_decision.requested, { model = "large", effort = "high" })
  respond(request.id, { stopReason = "end_turn" })
end

T["dead economical Session retains queued input and unknown delivery recovery for resume"] = function()
  local session = start(true)
  local failed_id = candidate_prompt(session)
  local chat = assert(require("louiselm.ui.chat").new(api))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(chat:submit("undelivered follow-up"))
  wait_for(function()
    return #session:queue_inspect().entries == 1
  end)
  local timer = assert(nvim.uv.new_timer())
  MiniTest.finally(function()
    timer:close()
  end)
  timer:start(0, 0, function()
    assert(nvim.in_fast_event())
    process.on_exit({ code = 23, signal = 0 })
  end)
  wait_for(function()
    return session:inspect().status == "error"
  end)
  local view = chat.views[session:inspect().id]
  wait_for(function()
    return session:queue_inspect().paused
  end)
  MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "undelivered follow-up")
  MiniTest.expect.equality(view.renderer:prompt_text(), "")
  MiniTest.expect.equality(session:inspect().routing_recovery, { turn_id = failed_id, reason = "delivery_unknown" })
  local text = table.concat(nvim.api.nvim_buf_get_lines(view.renderer.buffer, 0, -1, false), "\n")
  assert(text:find("Session cannot continue safely", 1, true), text)
  MiniTest.expect.equality({ session:prompt("cannot send") }, { nil, "session is not ready" })
  assert(session:dispose())
  query("SELECT preference FROM routing_preferences")
  session = assert(api:load_session("agent", "routing-session"))
  respond(1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  respond(2, { configOptions = options("small", "low") })
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  MiniTest.expect.equality(session:inspect().routing_recovery.reason, "delivery_unknown")
  assert(session:prompt("operator resumed", nil, { workload = "implementation" }))
  local request = baseline_prompt()
  respond(request.id, { stopReason = "end_turn" })
end

T["unavailable baseline retains the draft and recovery; later manual selection remains possible"] = function()
  local original_select = nvim.ui.select
  nvim.ui.select = function(_, _, callback)
    nvim.schedule(function()
      callback(nil)
    end)
  end
  MiniTest.finally(function()
    nvim.ui.select = original_select
  end)
  local session = start(true)
  local _, request = candidate_prompt(session)
  respond(request.id, failed_result())
  local unavailable = options("small", "low")
  unavailable[1].options = { { value = "small", name = "Small" } }
  local message = assert(Protocol.notification("session/update", {
    sessionId = "routing-session",
    update = { sessionUpdate = "config_option_update", configOptions = unavailable },
  }))
  process.options.stdout(nil, assert(Protocol.encode(message)) .. "\n")
  local chat = assert(require("louiselm.ui.chat").new(api))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  local view = chat.views[session:inspect().id]
  local sent = #process.writes
  assert(chat:submit("keep this continuation"))
  wait_for(function()
    return session:queue_inspect().active_status == "not_sent"
  end)
  MiniTest.expect.equality(#process.writes, sent)
  MiniTest.expect.equality(view.renderer:prompt_text(), "")
  MiniTest.expect.equality(session:queue_inspect().active.display_text, "keep this continuation")
  assert(session:inspect().routing_recovery)
  local text = table.concat(nvim.api.nvim_buf_get_lines(view.renderer.buffer, 0, -1, false), "\n")
  assert(text:find("restore the baseline or choose a manual pin", 1, true), text)
  assert(session:set_auto(false))
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  nvim.wait(30)
  wait_for(function()
    return not session:queue_inspect().pending
  end)
  local queue = session:queue_inspect()
  local entry, replaced = assert(queue.active), nil
  assert(session:queue_replace(entry.id, queue.revision, entry.prompt, function(ok, err)
    replaced = { ok, err }
  end, entry.metadata, entry.display_text, entry.contexts))
  wait_for(function()
    return replaced ~= nil
  end)
  ---@cast replaced table
  assert(replaced[1], replaced[2])
  local continued
  assert(session:queue_continue(session:queue_inspect().revision, function(ok, err)
    continued = { ok, err }
  end))
  wait_for(function()
    return continued ~= nil
  end)
  ---@cast continued table
  assert(continued[1], continued[2])
  request = latest("session/prompt")
  MiniTest.expect.equality(observed_decision.origin, "manual")
  respond(request.id, { stopReason = "end_turn" })
end

T["unconfirmed baseline and cancelled continuation do not consume recovery or dispatch the wrong pair"] = function()
  local session = start(true)
  local failed_id, request = candidate_prompt(session)
  respond(request.id, failed_result())
  assert(session:prompt("retained", nil, { workload = "implementation" }))
  request = latest("session/set_config_option")
  respond(request.id, { configOptions = options("small", "low") })
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  MiniTest.expect.equality(session:inspect().routing_recovery.turn_id, failed_id)
  assert(session:prompt("explicit retry", nil, { workload = "implementation" }))
  request = baseline_prompt()
  respond(request.id, { stopReason = "cancelled" })
  MiniTest.expect.equality(session:inspect().routing_recovery.turn_id, failed_id)
  assert(session:prompt("continue again", nil, { workload = "implementation" }))
  request = latest("session/prompt")
  MiniTest.expect.equality(observed_decision.selection.fallback_reason, "economical_failure")
  respond(request.id, { stopReason = "end_turn" })
  MiniTest.expect.equality(session:inspect().routing_recovery, nil)
end

T["Disposal during economical failure cannot release queued work or accept late completion"] = function()
  local original_select = nvim.ui.select
  nvim.ui.select = function(_, _, callback)
    nvim.schedule(function()
      callback(nil)
    end)
  end
  MiniTest.finally(function()
    nvim.ui.select = original_select
  end)
  local session = start(true)
  local failed_id, request = candidate_prompt(session)
  local chat = assert(require("louiselm.ui.chat").new(api))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(chat:submit("retain across disposal"))
  wait_for(function()
    return #session:queue_inspect().entries == 1
  end)
  local view = chat.views[session:inspect().id]
  local completions = 0
  session:on(function(event)
    if event.type == "error" then
      completions = completions + 1
      assert(session:dispose())
    end
  end)
  local sent = #process.writes
  respond(request.id, failed_result())
  respond(request.id, { stopReason = "end_turn" })
  wait_for(function()
    return session:inspect().status == "disposed"
  end)
  MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "retain across disposal")
  MiniTest.expect.equality(view.renderer:prompt_text(), "")
  MiniTest.expect.equality(completions, 1)
  MiniTest.expect.equality(session:inspect().status, "disposed")
  MiniTest.expect.equality(#process.writes, sent)
  MiniTest.expect.equality({ session:prompt("late continuation") }, { nil, "session is not ready" })
  MiniTest.expect.equality(
    nvim.json.decode(query("SELECT preference FROM routing_preferences")[1].preference).recovery.turn_id,
    failed_id
  )
end

T["a failed baseline continuation keeps recovery and a later manual option change wins"] = function()
  local session = start(true)
  local failed_id, request = candidate_prompt(session)
  respond(request.id, failed_result())
  assert(session:prompt("baseline continuation", nil, { workload = "implementation" }))
  request = baseline_prompt()
  respond(request.id, failed_result())
  MiniTest.expect.equality(session:inspect().routing_recovery.turn_id, failed_id)
  assert(session:set_config_option("effort", "low"))
  request = latest("session/set_config_option")
  respond(request.id, { configOptions = options("large", "low") })
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  assert(session:prompt("manual continuation", nil, { workload = "implementation" }))
  request = latest("session/prompt")
  MiniTest.expect.equality(observed_decision.requested, { model = "large", effort = "low" })
  MiniTest.expect.equality(observed_decision.origin, "manual")
  respond(request.id, { stopReason = "end_turn" })
end

-- Synthetic classifier over the same selectedContent/1 handshake as reader_spec.
local contract = require("louiselm.session.selected_content").key
local question = "Which steps are needed to finish this particular change?"
local function policy()
  return {
    disclosure = "prompt_and_recent_messages",
    recent_turns = 1,
    route = {
      agent = "helper",
      provider = "Other",
      model = "small",
      model_option_id = "model",
      options = { model = "small", effort = "low" },
    },
    limits = { input_bytes = 2048, output_bytes = 64, max_tokens = 20 },
  }
end

local function helper_request(method)
  wait_for(function()
    if helper == nil then
      return false
    end
    local last = helper.writes[#helper.writes]
    return last and last.method == method and not helper.responses[last.id]
  end)
  return helper.writes[#helper.writes]
end

local function initialize_helper()
  local init = helper_request("initialize")
  deliver(
    helper,
    Protocol.response(init.id, {
      protocolVersion = 1,
      agentCapabilities = { _meta = { [contract] = { version = 1 } } },
    })
  )
  local new = helper_request("session/new")
  MiniTest.expect.equality(new.params._meta[contract].timeout_ms, 2000)
  MiniTest.expect.equality(#new.params.mcpServers, 0)
  deliver(
    helper,
    Protocol.response(new.id, {
      sessionId = "classifier",
      configOptions = options("small", "low"),
      _meta = new.params._meta,
    })
  )
end

local function update(peer, kind, text)
  deliver(
    peer,
    Protocol.notification("session/update", {
      sessionId = peer == helper and "classifier" or "routing-session",
      update = { sessionUpdate = kind, content = { type = "text", text = text } },
    })
  )
end

local function answer_helper(request, text)
  update(helper, "agent_message_chunk", text)
  deliver(helper, Protocol.response(request.id, { stopReason = "end_turn", usage = { totalTokens = 17 } }))
end

local function helper_cost()
  deliver(
    helper,
    Protocol.notification("session/update", {
      sessionId = "classifier",
      update = { sessionUpdate = "usage_update", used = 10, size = 100, cost = { amount = 0.01, currency = "USD" } },
    })
  )
end

T["bounded classification selects only an approved pair and records spend once"] = function()
  local session = start(true, policy())
  local classifying = false
  session:on(function(event)
    if event.type == "classifier_changed" then
      local state = session:inspect()
      assert(state.turn_id == event.data.turn_id)
      if state.classifier and state.classifier.classifying then
        assert(not nvim.in_fast_event() and not state.routing_decision)
        classifying = true
      end
    end
  end)
  local id = assert(session:prompt(question))
  helper_request("initialize")
  assert(classifying, "no classifying refresh")
  local grant = assert(session:inspect().classifier)
  MiniTest.expect.equality(
    { grant.provider, grant.model, grant.recent_turns, grant.input_bytes },
    { "Other", "small", 1, 2048 }
  )
  initialize_helper()
  local request = helper_request("session/prompt")
  local input = nvim.json.decode(request.params.prompt[1].text)
  MiniTest.expect.equality(input.prompt, question)
  MiniTest.expect.equality(input.workloads, { "implementation" })
  helper_cost()
  answer_helper(request, "1")
  local model = latest("session/set_config_option")
  MiniTest.expect.equality(model.params.value, "small")
  respond(model.id, { configOptions = options("small") })
  local effort = latest("session/set_config_option")
  MiniTest.expect.equality(effort.params.value, "low")
  respond(effort.id, { configOptions = options("small", "low") })
  respond(latest("session/prompt").id, { stopReason = "end_turn" })
  local rows = query("SELECT turn_id, data FROM admission_events WHERE phase='decision' ORDER BY rowid")
  MiniTest.expect.equality(#rows, 2)
  MiniTest.expect.equality(nvim.json.decode(rows[1].data).parent_turn_id, id)
  local selection = nvim.json.decode(rows[2].data).selection
  MiniTest.expect.equality(selection.classifier.outcome, "selected")
  MiniTest.expect.equality(selection.classifier.turn_id, rows[1].turn_id)
  MiniTest.expect.equality(selection.classifier.deadline_ms, 2000)
  MiniTest.expect.equality(selection.classifier.disclosure, {
    provider = "Other",
    model = "small",
    recent_turns = 0,
    input_bytes = #request.params.prompt[1].text,
  })
  wait_for(function()
    return session:inspect().classifier.usage ~= nil
  end)
  local state = session:inspect()
  MiniTest.expect.equality(state.routing_decision, observed_decision)
  MiniTest.expect.equality(state.classifier.usage.tokens.total_tokens.total, 17)
  MiniTest.expect.equality(#state.classifier.usage.costs, 0) -- Only a cumulative reading.
  state.routing_decision.selection.classifier.outcome = "edited"
  MiniTest.expect.equality(session:inspect().routing_decision.selection.classifier.outcome, "selected")
  selection.classifier.disclosure.prompt = question
  assert(not require("louiselm.routing.routing").valid_selection(selection))
  MiniTest.expect.equality(selection.qualification.report_id, "comparison")
  assert(not nvim.json.encode(rows):find(question, 1, true))
  local spend = query(
    [[SELECT provider, model, data FROM turns JOIN turn_events ON turns.id=turn_id WHERE agent='helper' AND kind='outcome']]
  )
  local cost =
    query([[SELECT data FROM turns JOIN turn_events ON turns.id=turn_id WHERE agent='helper' AND kind='cost']])
  MiniTest.expect.equality(nvim.json.decode(cost[1].data).cost, { amount = 0.01, currency = "USD" })
  MiniTest.expect.equality(#spend, 1)
  MiniTest.expect.equality(spend[1].provider, "Other")
  MiniTest.expect.equality(nvim.json.decode(spend[1].model), "small")
  MiniTest.expect.equality(nvim.json.decode(spend[1].data).usage.total_tokens, 17)
end

local function baseline(outcome)
  local request = latest("session/prompt")
  MiniTest.expect.equality(observed_decision.requested.model, "large")
  if outcome then
    MiniTest.expect.equality(observed_decision.selection.classifier.outcome, outcome)
  end
  respond(request.id, { stopReason = "end_turn" })
end

T["Reader approval alone never discloses an ambiguous submission"] = function()
  local grant = policy()
  local session = start(true, nil, {
    enabled = true,
    paths = { "/project/source.rs" },
    min_bytes = 512,
    requests = 1,
    candidate = grant.route,
    workload = "implementation",
    policy_revision = "policy-1",
    limits = grant.limits,
  })
  local reader = assert(session:inspect().reader)
  assert(reader.enabled and reader.runtime == "verified")
  assert(session:prompt(question))
  baseline()
  MiniTest.expect.equality(observed_decision.selection.fallback_reason, "workload_unknown")
  assert(not helper and not session:inspect().classifier)
  local _, request = candidate_prompt(session)
  MiniTest.expect.equality(observed_decision.reason, "qualified")
  respond(request.id, { stopReason = "end_turn" })
  assert(not helper)
end

T["a new out-of-range answer restores baseline after an earlier classified selection"] = function()
  local session = start(true, policy())
  assert(session:prompt(question))
  initialize_helper()
  answer_helper(helper_request("session/prompt"), "1")
  respond(latest("session/set_config_option").id, { configOptions = options("small") })
  respond(latest("session/set_config_option").id, { configOptions = options("small", "low") })
  respond(latest("session/prompt").id, { stopReason = "end_turn" })
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  local previous = observed_decision.selection.classifier
  assert(previous.outcome == "selected" and helper.closed)
  helper = nil
  assert(session:prompt(question))
  initialize_helper()
  local request = helper_request("session/prompt")
  MiniTest.expect.equality(nvim.json.decode(request.params.prompt[1].text).workloads, { "implementation" })
  answer_helper(request, "2")
  local main = baseline_prompt()
  local receipt = observed_decision.selection.classifier
  MiniTest.expect.equality(receipt.outcome, "invalid_answer")
  assert(receipt.turn_id ~= previous.turn_id)
  MiniTest.expect.equality(api:list_sessions(), { session.state.id })
  respond(main.id, { stopReason = "end_turn" })
end

T["short follow-up stays private when encoding drops its only exchange"] = function()
  local session = start(true, policy())
  assert(session:prompt("recent", nil, { workload = "other" }))
  local request = latest("session/prompt")
  update(process, "agent_message_chunk", string.rep("x", 2000))
  respond(request.id, { stopReason = "end_turn" })
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  assert(session:prompt("go on"))
  baseline("missing_context")
  assert(not helper and not observed_decision.selection.classifier.disclosure)
end

T["failed classifier retains observed tokens against its parent without selecting a pair"] = function()
  local session = start(true, policy())
  local parent = assert(session:prompt(question))
  initialize_helper()
  local request = helper_request("session/prompt")
  update(helper, "agent_message_chunk", "1")
  local failure = failed_result()
  failure.usage = { totalTokens = 23 }
  deliver(helper, Protocol.response(request.id, failure))
  baseline("worker_failed")
  local receipt = observed_decision.selection.classifier
  local rows = query([[SELECT a.data AS decision, e.data AS outcome FROM admission_events a
    JOIN turn_events e USING(turn_id) WHERE a.phase='decision' AND e.kind='outcome'
    AND a.turn_id=']] .. receipt.turn_id .. "'")
  MiniTest.expect.equality(#rows, 1)
  MiniTest.expect.equality(nvim.json.decode(rows[1].decision).parent_turn_id, parent)
  local outcome = nvim.json.decode(rows[1].outcome)
  MiniTest.expect.equality({ outcome.outcome, outcome.usage.total_tokens }, { "failed", 23 })
  wait_for(function()
    return session:inspect().classifier.usage ~= nil
  end)
  MiniTest.expect.equality(session:inspect().classifier.usage.tokens.total_tokens.total, 23)
end

T["classifier disclosure is explicit and independently validated in both schemas"] = function()
  local invalid = policy()
  invalid.disclosure = "reader"
  invalid.route.agent = "missing"
  invalid.route.options.model = "other"
  invalid.recent_turns = 0
  invalid.limits.max_tokens = 8193
  invalid.limits.timeout_ms = 30000
  local agents = { main = { command = "fake", provider = "OpenAI", auto = { model = "large", classifier = invalid } } }
  local owner, problems = Session.new(agents)
  assert(not owner)
  local function check(errors)
    local found = {}
    for _, problem in ipairs(errors) do
      found[problem.path] = true
    end
    for _, path in ipairs({ "route", "disclosure", "recent_turns", "limits.max_tokens", "limits.timeout_ms" }) do
      assert(found["agents.main.auto.classifier." .. path], nvim.inspect(errors))
    end
    return found
  end
  assert(check(problems)["agents.main.auto.classifier.route.agent"])
  check(require("louiselm.schema").validate(require("louiselm.config").schema, { agents = agents }))
end

for _, case in ipairs({
  "unset",
  "pin",
  "unapproved",
  "wrong Provider",
  "missing context",
  "input cap",
  "known workload",
  "uneconomical",
}) do
  T["no classifier on " .. case] = function()
    local config = policy()
    if case == "wrong Provider" then
      config.route.provider = "Unapproved"
    end
    if case == "unset" then
      config = nil
    end
    local session = start(case ~= "unapproved", config)
    if case == "uneconomical" then
      decide("approve")
    end
    if case == "pin" then
      assert(session:set_auto(false))
      wait_for(function()
        return session:inspect().status == "ready"
      end)
    end
    if case == "known workload" then
      candidate_prompt(session)
    else
      local text = case == "missing context" and "do that" or case == "input cap" and string.rep("x", 2040) or question
      assert(session:prompt(text))
      baseline(({
        ["missing context"] = "missing_context",
        ["input cap"] = "input_limit",
        ["wrong Provider"] = "unsupported_route",
        unapproved = "no_candidate",
        uneconomical = "no_candidate",
      })[case])
    end
    MiniTest.expect.equality(helper, nil)
    local state = session:inspect()
    MiniTest.expect.equality(state.routing_decision, observed_decision)
    MiniTest.expect.equality(state.classifier == nil, case == "unset")
    local selection = state.routing_decision.selection
    if selection and selection.classifier then
      MiniTest.expect.equality(selection.classifier.disclosure, nil)
    end
  end
end

T["queued follow-up shares only the latest complete exchange and frozen explicit metadata"] = function()
  local session = start(true, policy())
  assert(session:prompt("old", nil, { workload = "other" }))
  local first = latest("session/prompt")
  update(process, "agent_message_chunk", "old response")
  respond(first.id, { stopReason = "end_turn" })
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  assert(session:prompt("recent", nil, { workload = "other" }))
  local second = latest("session/prompt")
  local queued
  local metadata =
    { skill = "unmatched", phase = { primary = "review", source = "explicit", secondary = {}, confidence = 1 } }
  assert(
    session:enqueue({ { type = "text", text = "private Skill body" }, { type = "text", text = "go on" } }, function(id)
      queued = id
    end, metadata, "go on")
  )
  metadata.skill = "changed"
  wait_for(function()
    return queued ~= nil
  end)
  assert(not helper)
  update(process, "agent_thought_chunk", "private thought")
  deliver(
    process,
    Protocol.notification("session/update", {
      sessionId = "routing-session",
      update = {
        sessionUpdate = "tool_call",
        toolCallId = "id",
        title = "tool",
        status = "completed",
        rawOutput = "private tool",
      },
    })
  )
  update(process, "agent_message_chunk", "visible reply")
  respond(second.id, { stopReason = "end_turn" })
  helper_request("initialize")
  initialize_helper()
  local request = helper_request("session/prompt")
  local raw = request.params.prompt[1].text
  assert(not raw:find("private") and not raw:find("old"))
  local input = nvim.json.decode(raw)
  MiniTest.expect.equality(input.prompt, "go on")
  MiniTest.expect.equality(input.recent, { { user = "recent", assistant = "visible reply" } })
  MiniTest.expect.equality(input.skill, "unmatched")
  MiniTest.expect.equality(input.phase.primary, "review")
  answer_helper(request, "0")
  baseline("uncertain")
  local state = session:inspect()
  MiniTest.expect.equality(state.routing_decision.selection.classifier.disclosure.recent_turns, 1)
  assert(not nvim.json.encode(state.routing_decision):find("visible reply", 1, true))
end

for _, case in ipairs({
  "unsupported",
  "effort",
  "forbidden_tool",
  "invalid_answer",
  "output_limit",
  "stale",
  "changed context",
}) do
  T["classifier falls back on " .. case] = function()
    local config = policy()
    if case == "effort" then
      config.route.options.effort = "unsupported"
    end
    local session = start(true, config)
    assert(session:prompt(question))
    local init = helper_request("initialize")
    if case == "unsupported" then
      deliver(helper, Protocol.response(init.id, { protocolVersion = 1, agentCapabilities = {} }))
    else
      initialize_helper()
      if case ~= "effort" then
        local request = helper_request("session/prompt")
        if case == "forbidden_tool" then
          deliver(
            helper,
            Protocol.notification(
              "session/update",
              { sessionId = "classifier", update = { sessionUpdate = "tool_call", toolCallId = "id", title = "tool" } }
            )
          )
        elseif case == "changed context" then
          update(process, "agent_message_chunk", "late context")
        else
          if case == "stale" then
            decide("reject")
          end
          answer_helper(
            request,
            case == "invalid_answer" and '1 {"model":"invented"}'
              or case == "output_limit" and string.rep("1", 65)
              or "1"
          )
        end
      end
    end
    baseline(
      ({ unsupported = "unsupported_runtime", effort = "unsupported_route", ["changed context"] = "stale" })[case]
        or case
    )
    if case == "unsupported" or case == "effort" then
      for _, write in ipairs(helper.writes) do
        assert(write.method ~= "session/prompt")
      end
    end
    assert(helper.closed)
    assert(not nvim.json.encode(query("SELECT data FROM admission_events")):find("invented"))
  end
end

local function clock(session)
  local now, expire, stopped, closed = 0, nil, false, false
  session.classifier_clock = {
    hrtime = function()
      return now
    end,
    new_timer = function()
      return {
        start = function(_, ms, _, callback)
          assert(ms == 2000)
          expire = callback
          return 0
        end,
        stop = function()
          stopped = true
        end,
        close = function()
          closed = true
        end,
      }
    end,
  }
  return function(fire)
    now = 2000000000
    if fire then
      assert(expire)()
    end
  end, function()
    assert(stopped and closed)
  end
end

for _, case in ipairs({ "startup", "write", "reply", "timer", "cancel", "dispose", "options", "cancel failure" }) do
  T["classifier ownership at " .. case] = function()
    local session = start(true, policy())
    local expire, check = clock(session)
    local parent = assert(session:prompt(question))
    helper_request("initialize")
    if case == "startup" then
      expire(false)
    end
    if case == "write" then
      local child = assert(api:get_session(api:list_sessions()[2]))
      child:on(function(event)
        if event.type == "state_changed" and event.data.status == "prompting" then
          expire(false)
        end
      end)
    end
    initialize_helper()
    if case ~= "startup" and case ~= "write" then
      local request = helper_request("session/prompt")
      if case == "cancel" then
        assert(session:cancel())
      elseif case == "dispose" then
        assert(session:dispose())
      elseif case == "options" then
        deliver(
          process,
          Protocol.notification("session/update", {
            sessionId = "routing-session",
            update = {
              sessionUpdate = "config_option_update",
              configOptions = options("large", "low"),
            },
          })
        )
      elseif case == "timer" or case == "cancel failure" then
        helper_cost()
        helper.reject_cancel = case == "cancel failure"
        expire(true)
        wait_for(function()
          return helper.closed
        end)
      else
        expire(false)
      end
      answer_helper(request, "1")
      deliver(helper, Protocol.response(request.id, { stopReason = "end_turn" }))
    end
    local unsent = case == "cancel" or case == "dispose" or case == "options"
    local expected = ({
      options = "stale",
      cancel = "cancelled",
      dispose = "cancelled",
      ["cancel failure"] = "cleanup_failed",
    })[case] or "deadline"
    if not unsent then
      baseline(expected)
    end
    wait_for(function()
      return helper.closed
    end)
    check()
    local sent = 0
    for _, write in ipairs(process.writes) do
      assert(write.method ~= "session/set_config_option")
      if write.method == "session/prompt" then
        sent = sent + 1
      end
    end
    MiniTest.expect.equality(sent, unsent and 0 or 1)
    if case == "startup" or case == "write" then
      for _, write in ipairs(helper.writes) do
        assert(write.method ~= "session/prompt")
      end
    end
    local decision = query("SELECT data FROM admission_events WHERE phase='decision' AND turn_id='" .. parent .. "'")
    local receipt = nvim.json.decode(decision[1].data).selection.classifier
    MiniTest.expect.equality(receipt.outcome, expected)
    MiniTest.expect.equality(session:inspect().routing_decision.selection.classifier, receipt)
    MiniTest.expect.equality(receipt.disclosure == nil, case == "startup" or case == "write")
    if case == "cancel" then
      assert(session:prompt("next", nil, { workload = "other" }))
      baseline()
      assert(not session:inspect().routing_decision.selection.classifier)
      assert(not session:inspect().classifier.usage)
    end
    local cancellations = {}
    for _, write in ipairs(helper.writes) do
      if write.method == "session/cancel" then
        table.insert(cancellations, write.params.sessionId)
      end
    end
    MiniTest.expect.equality(cancellations, (unsent or case == "timer") and { "classifier" } or {})
    if case == "timer" then
      MiniTest.expect.equality(receipt.elapsed_ms, 2000)
      local costs = query("SELECT data FROM turn_events WHERE kind='cost' AND turn_id='" .. receipt.turn_id .. "'")
      MiniTest.expect.equality(nvim.json.decode(costs[1].data).cost, { amount = 0.01, currency = "USD" })
      local outcome = query("SELECT data FROM turn_events WHERE kind='outcome' AND turn_id='" .. receipt.turn_id .. "'")
      MiniTest.expect.equality(nvim.json.decode(outcome[1].data).usage, nil)
      wait_for(function()
        return session:inspect().classifier.usage ~= nil
      end)
      local usage = assert(session:inspect().classifier.usage)
      assert(not usage.tokens.total_tokens and #usage.costs == 0)
    end
  end
end
T["approval revoked during helper startup blocks disclosure before the wire"] = function()
  local session = start(true, policy())
  assert(session:prompt(question))
  helper_request("initialize")
  decide("reject")
  initialize_helper()
  baseline("worker_failed")
  for _, write in ipairs(helper.writes) do
    assert(write.method ~= "session/prompt")
  end
end

T["a changed context after classification invalidates the candidate before dispatch"] = function()
  local session = start(true, policy())
  local rejected
  assert(session:prompt(question, function(_, err)
    rejected = err
  end))
  helper_request("initialize")
  initialize_helper()
  answer_helper(helper_request("session/prompt"), "1")
  local model = latest("session/set_config_option")
  update(process, "agent_message_chunk", "context changed")
  respond(model.id, { configOptions = options("small") })
  wait_for(function()
    return rejected or #process.writes > 3
  end)
  assert(rejected and rejected:find("changed"), nvim.inspect(process.writes[#process.writes]))
  MiniTest.expect.equality(#process.writes, 3)
end

return T
