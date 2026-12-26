local MiniTest = require("mini.test")
local Control = require("louiselm.ui.session_control")
local T = MiniTest.new_set()
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim

local function wait_for(predicate)
  assert(nvim.wait(1000, predicate, 1), "control did not settle")
end

-- Doubles retain the asynchronous production signatures. Readiness is delivered
-- from a real fast callback, so attaching a child must cross the scheduling seam.
local function fixture(skills_policy, skill_paths)
  local children, attached = {}, {}
  local api = {}
  function api:create_session(agent, options, ready)
    local child = {
      state = {
        id = "child-" .. (#children + 1),
        agent = agent,
        status = "starting",
        working_dir = options.cwd,
        current_turn = 0,
        config_options = {},
        skills_policy = skills_policy or "native",
      },
      changes = {},
      prompts = {},
      listeners = {},
      ready = ready,
    }
    function child:inspect()
      return nvim.deepcopy(self.state)
    end
    function child:on(callback)
      self.listeners[callback] = true
      return function()
        self.listeners[callback] = nil
      end
    end
    function child:emit(kind, data)
      for callback in pairs(self.listeners) do
        callback({ type = kind, session_id = self.state.id, data = data })
      end
    end
    function child:set_config_option(id, value, callback)
      self.state.status = "configuring"
      self.changes[#self.changes + 1] = { id = id, value = value, callback = callback }
      return #self.changes
    end
    function child:prompt(prompt, callback, metadata)
      self.prompts[#self.prompts + 1] = prompt
      self.complete, self.metadata = callback, metadata
      self.state.current_turn = self.state.current_turn + 1
      self.state.turn_id = self.state.id .. "-turn"
      self.state.status = "admitting"
      return self.state.turn_id
    end
    function child:cancel()
      self.cancelled = true
      if self.state.status == "admitting" then
        -- Session:cancel (lifecycle.lua) invokes the completion failure before
        -- cancelled settlement when admission has not dispatched a turn.
        local message = "Admission cancelled; prompt was not sent"
        self:emit("prompt_rejected", { turn_id = self.state.turn_id, message = message })
        self.complete(nil, message)
        self:emit("admission_settled", { turn_id = self.state.turn_id, result = "cancelled" })
        self.state.status = "ready"
        self:emit("state_changed", { status = "ready", previous_status = "admitting" })
        return true
      end
      self.state.status = "cancelling"
      return true
    end
    function child:dispose(reason)
      if self.dispose_failure then
        return false, self.dispose_failure
      end
      self.state.status = "disposed"
      self.state.disposal_reason = reason
      self.disposed = true
      self:emit("state_changed", { status = "disposed" })
      return true
    end
    children[#children + 1] = child
    return child
  end
  local control = Control.new(api, function(session)
    assert(not nvim.in_fast_event(), "UI attachment in fast event")
    attached[#attached + 1] = session
    return 100 + #attached
  end, skill_paths)
  MiniTest.finally(function()
    control:dispose()
  end)
  local function ready(index, options)
    local child = children[index]
    local timer = assert(nvim.uv.new_timer())
    timer:start(1, 0, function()
      timer:close()
      child.state.status = "ready"
      child.state.acp_session_id = "acp-" .. index
      child.state.config_options = options or {}
      child.ready(child)
    end)
  end
  return control, children, attached, ready
end

local function request(id)
  return { action = "start", id = id, agent = "mock", cwd = "/tmp", prompt = "task " .. id }
end

T["control does not report terminal cleanup before the Session Disposal fence"] = function()
  local control, children = fixture()
  local req = request("pending-disposal-fence")
  req.timeout_ms = false
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  local child = children[1]
  local complete
  function child:dispose(_, callback)
    self.state.status = "disposing"
    complete = function()
      self.state.status = "disposed"
      self.disposed = true
      callback(true)
    end
    return true
  end
  local pending = assert(control:request({ action = "cancel", id = req.id }))
  MiniTest.expect.equality(pending.phase, "cancelling")
  MiniTest.expect.equality(pending.status, "disposing")
  assert(complete)
  complete()
  wait_for(function()
    return assert(control:request({ action = "inspect", id = req.id })).phase == "cancelled"
  end)
  MiniTest.expect.equality(assert(control:request({ action = "inspect", id = req.id })).status, "disposed")
end

T["control reports a failed Disposal fence instead of a cancelled child"] = function()
  local control, children = fixture()
  local req = request("failed-disposal-fence")
  req.timeout_ms = false
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  local complete
  children[1].dispose = function(self, _, callback)
    self.state.status = "disposing"
    complete = function()
      self.state.status = "error"
      callback(false, "fence outcome unknown")
    end
    return true
  end
  assert(control:request({ action = "cancel", id = req.id }))
  complete()
  local state = assert(control:request({ action = "inspect", id = req.id }))
  MiniTest.expect.equality(state.phase, "failed")
  MiniTest.expect.equality(state.status, "error")
  assert(state.error:find("fence outcome unknown", 1, true))
end

local function options(model)
  return {
    { id = "model", type = "select", current_value = model, options = { { value = "a" }, { value = "b" } } },
    { id = "effort", type = "select", current_value = "low", options = { { value = "low" }, { value = "high" } } },
  }
end

local function acknowledge(child, index, replacement)
  nvim.schedule(function()
    child.state.status = "ready"
    child.state.config_options = replacement
    child.changes[index].callback(replacement)
  end)
end

T["phase starts resolve dependent categories only after the explicit Model and refuse changed choices"] = function()
  local control, children, _, ready = fixture()
  control.agents.mock = { delegation_defaults = { design = { model = "a", effort = "high" } } }
  local req = request("phase")
  req.task_phase, req.options = "design", { { id = "engine", value = "b" } }
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  local child = children[1]
  local before = options("a")
  before[1].category, before[1].id = "model", "engine"
  ready(1, { before[1] })
  wait_for(function()
    return #child.changes == 1
  end)
  MiniTest.expect.equality(child.changes[1].value, "b")
  local replacement = nvim.deepcopy(before)
  replacement[1].current_value = "b"
  replacement[2].category, replacement[2].id = "thought_level", "depth"
  acknowledge(child, 1, replacement)
  wait_for(function()
    return #child.changes == 2
  end)
  MiniTest.expect.equality({ child.changes[2].id, child.changes[2].value }, { "depth", "high" })
  local changed = nvim.deepcopy(replacement)
  changed[1].current_value, changed[2].current_value = "a", "high"
  acknowledge(child, 2, changed)
  wait_for(function()
    return child.disposed
  end)
  assert(assert(control:request(req)).error:find("engine", 1, true))
  MiniTest.expect.equality(#child.prompts, 0)
end

T["phase defaults refuse missing or ambiguous access without changing permissions"] = function()
  local control, children, _, ready = fixture()
  control.agents.mock = { delegation_defaults = { design = { mode = "full" } } }
  for index, phrase in ipairs({ "does not advertise mode", "ambiguous advertised mode" }) do
    local req = request(phrase)
    req.task_phase = "design"
    assert(control:request(req))
    wait_for(function()
      return #children == index
    end)
    local choices = options("a")
    if index == 2 then
      choices[1].category, choices[2].category = "mode", "mode"
    end
    ready(index, choices)
    wait_for(function()
      return children[index].disposed
    end)
    assert(assert(control:request(req)).error:find(phrase, 1, true))
    MiniTest.expect.equality(#children[index].changes, 0)
    MiniTest.expect.equality(#children[index].prompts, 0)
  end
end

T["start is idempotent across async creation and preserves explicit assignments"] = function()
  local control, children, attached, ready = fixture()
  local first = request("first")
  first.options = { { id = "model", value = "b" }, { id = "effort", value = "high" } }
  first.parent_turn_id = "parent-turn"
  first.context = { { name = "brief", text = "explicit context" } }
  assert(control:request(first))
  assert(control:request(first))
  local second = request("second")
  second.cwd = "/var/tmp"
  assert(control:request(second))
  wait_for(function()
    return #children == 2
  end)
  ready(2)
  ready(1, options("a"))
  wait_for(function()
    return #children[1].changes == 1 and #children[2].prompts == 1
  end)
  MiniTest.expect.equality(#attached, 2)
  MiniTest.expect.equality(children[2].state.working_dir, "/var/tmp")
  MiniTest.expect.equality(children[2].prompts, { "task second" })
  MiniTest.expect.equality(#children[1].prompts, 0)
  acknowledge(children[1], 1, options("b"))
  wait_for(function()
    return #children[1].changes == 2
  end)
  local replacement = options("b")
  replacement[2].current_value = "high"
  acknowledge(children[1], 2, replacement)
  wait_for(function()
    return #children[1].prompts == 1
  end)
  MiniTest.expect.equality(children[1].metadata.parent_turn_id, "parent-turn")
  assert(nvim.inspect(children[1].prompts[1]):find("explicit context", 1, true))
  assert(control:request(first))
  first.prompt = "different assignment"
  local value, err = control:request(first)
  MiniTest.expect.equality(value, nil)
  assert(assert(err):find("different", 1, true))
  MiniTest.expect.equality(#children, 2)
end

T["contradictory option ACK refuses dispatch and retains failed operation"] = function()
  local control, children, _, ready = fixture()
  local req = request("bad-ack")
  req.options = { { id = "model", value = "b" } }
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  ready(1, options("a"))
  wait_for(function()
    return #children[1].changes == 1
  end)
  acknowledge(children[1], 1, options("a"))
  wait_for(function()
    return assert(control:request({ action = "inspect", id = req.id })).phase == "failed"
  end)
  local state = assert(control:request({ action = "inspect", id = req.id }))
  assert(assert(state.error):find("confirm", 1, true))
  MiniTest.expect.equality(state.status, "disposed")
  MiniTest.expect.equality(children[1].disposed, true)
  MiniTest.expect.equality(next(children[1].listeners), nil)
  MiniTest.expect.equality(#children[1].prompts, 0)
  state.live, state.activity = nil, nil -- Only inspect adds observations.
  MiniTest.expect.equality(control:request({ action = "cancel", id = req.id }), state)
  assert(control:request(req))
  MiniTest.expect.equality(#children, 1)
end

T["cancel during configuration prevents a late ACK from sending"] = function()
  local control, children, _, ready = fixture()
  local req = request("cancel-me")
  req.options = { { id = "model", value = "b" } }
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  ready(1, options("a"))
  wait_for(function()
    return #children[1].changes == 1
  end)
  local state = assert(control:request({ action = "cancel", id = req.id }))
  MiniTest.expect.equality(state.phase, "cancelled")
  MiniTest.expect.equality(state.status, "disposed")
  MiniTest.expect.equality(children[1].disposed, true)
  acknowledge(children[1], 1, options("b"))
  nvim.wait(20, function()
    return false
  end)
  MiniTest.expect.equality(#children[1].prompts, 0)
end

T["a dependent choice rejected after a Model change cannot dispatch"] = function()
  local control, children, _, ready = fixture()
  local req = request("dependent-choice")
  req.options = { { id = "model", value = "b" }, { id = "effort", value = "high" } }
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  ready(1, options("a"))
  wait_for(function()
    return #children[1].changes == 1
  end)
  local replacement = options("b")
  replacement[2].options = { { value = "low" } }
  acknowledge(children[1], 1, replacement)
  wait_for(function()
    return #children[1].changes == 2
  end)
  children[1].changes[2].callback(nil, "effort is no longer advertised for this Model")
  wait_for(function()
    return assert(control:request({ action = "inspect", id = req.id })).phase == "failed"
  end)
  MiniTest.expect.equality(#children[1].prompts, 0)
  assert(control:request(req))
  MiniTest.expect.equality(#children, 1)
end

T["failed pre-dispatch cleanup reports the actual state and disposal error"] = function()
  local control, children, _, ready = fixture()
  local req = request("cleanup-error")
  req.options = { { id = "model", value = "b" } }
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  local child = children[1]
  child.dispose_failure = "close refused"
  ready(1, options("a"))
  wait_for(function()
    return #child.changes == 1
  end)
  acknowledge(child, 1, options("a"))
  wait_for(function()
    return assert(control:request({ action = "inspect", id = req.id })).phase == "failed"
  end)
  local state = assert(control:request({ action = "inspect", id = req.id }))
  MiniTest.expect.equality(state.status, "ready")
  assert(assert(state.error):find("close refused", 1, true))
  assert(state.error:find("confirm", 1, true))
  child.dispose_failure = nil
  local retried = assert(control:request({ action = "cancel", id = req.id }))
  MiniTest.expect.equality(retried.phase, "failed")
  MiniTest.expect.equality(retried.status, "disposed")
  MiniTest.expect.equality(child.disposed, true)
end

T["a failed uncertain dispatch retains its child for inspection"] = function()
  local control, children, _, ready = fixture()
  local req = request("uncertain-dispatch")
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  ready(1)
  wait_for(function()
    return #children[1].prompts == 1
  end)
  local child = children[1]
  child:emit("admission_settled", { result = "uncertain" })
  child.complete(nil, "dispatch outcome unknown")
  wait_for(function()
    return assert(control:request({ action = "inspect", id = req.id })).phase == "failed"
  end)
  local state = assert(control:request({ action = "inspect", id = req.id }))
  MiniTest.expect.equality(state.admission, "uncertain")
  MiniTest.expect.equality(state.status, "admitting")
  MiniTest.expect.equality(child.disposed, nil)
  state.live, state.activity = nil, nil -- Only inspect adds observations.
  MiniTest.expect.equality(control:request({ action = "cancel", id = req.id }), state)
end

T["a rejected admission disposes its child after the not-sent settlement"] = function()
  local control, children, _, ready = fixture()
  local req = request("rejected-admission")
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  ready(1)
  wait_for(function()
    return #children[1].prompts == 1
  end)
  local child = children[1]
  child:emit("admission_settled", { result = "not_sent" })
  child.state.status = "ready"
  child.complete(nil, "admission rejected")
  wait_for(function()
    return assert(control:request({ action = "inspect", id = req.id })).phase == "failed"
  end)
  local state = assert(control:request({ action = "inspect", id = req.id }))
  MiniTest.expect.equality(state.admission, "not_sent")
  MiniTest.expect.equality(state.status, "disposed")
  MiniTest.expect.equality(child.disposed, true)
end

T["a child taken over by a person is retained when configuration fails"] = function()
  local control, children, _, ready = fixture()
  local req = request("human-takeover")
  req.options = { { id = "model", value = "b" } }
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  ready(1, options("a"))
  wait_for(function()
    return #children[1].changes == 1
  end)
  local child = children[1]
  child.state.current_turn = 1
  child.state.status = "prompting"
  child.changes[1].callback(nil, "option rejected")
  wait_for(function()
    return assert(control:request({ action = "inspect", id = req.id })).phase == "failed"
  end)
  local state = assert(control:request({ action = "inspect", id = req.id }))
  MiniTest.expect.equality(state.status, "prompting")
  MiniTest.expect.equality(child.disposed, nil)
end

T["cancelling a child taken over by a person cannot cancel their turn"] = function()
  local control, children, _, ready = fixture()
  local req = request("human-cancel")
  req.options = { { id = "model", value = "b" } }
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  ready(1, options("a"))
  wait_for(function()
    return #children[1].changes == 1
  end)
  local child = children[1]
  child.state.current_turn, child.state.turn_id, child.state.status = 1, "human-turn", "prompting"
  local state = assert(control:request({ action = "cancel", id = req.id }))
  MiniTest.expect.equality(state.phase, "failed")
  MiniTest.expect.equality(state.status, "prompting")
  MiniTest.expect.equality(child.cancelled, nil)
  MiniTest.expect.equality(child.disposed, nil)
end

T["a queued admission rejection cannot dispose a newer human turn"] = function()
  local control, children, _, ready = fixture()
  local req = request("human-after-rejection")
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  ready(1)
  wait_for(function()
    return #children[1].prompts == 1
  end)
  local child = children[1]
  child:emit("admission_settled", { result = "not_sent", turn_id = child.state.turn_id })
  child.complete(nil, "admission rejected")
  child.state.current_turn, child.state.turn_id, child.state.status = 2, "human-turn", "prompting"
  wait_for(function()
    return assert(control:request({ action = "inspect", id = req.id })).phase == "failed"
  end)
  local state = assert(control:request({ action = "inspect", id = req.id }))
  MiniTest.expect.equality(state.status, "prompting")
  MiniTest.expect.equality(child.disposed, nil)
end

T["a deadline cannot dispose a child taken over by a person"] = function()
  local control, children, _, ready = fixture()
  local req = request("human-before-deadline")
  req.timeout_ms = 100
  req.options = { { id = "model", value = "b" } }
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  ready(1, options("a"))
  wait_for(function()
    return #children[1].changes == 1
  end)
  local child = children[1]
  child.state.current_turn, child.state.turn_id, child.state.status = 1, "human-turn", "prompting"
  wait_for(function()
    return assert(control:request({ action = "inspect", id = req.id })).phase == "timed_out"
  end)
  local state = assert(control:request({ action = "inspect", id = req.id }))
  MiniTest.expect.equality(state.status, "prompting")
  MiniTest.expect.equality(child.disposed, nil)
end

T["cancel during admission reports cancellation despite the completion failure callback"] = function()
  local control, children, _, ready = fixture()
  assert(control:request(request("admission-cancel")))
  wait_for(function()
    return #children == 1
  end)
  ready(1)
  wait_for(function()
    return #children[1].prompts == 1
  end)
  assert(control:request({ action = "cancel", id = "admission-cancel" }))
  wait_for(function()
    local state = assert(control:request({ action = "inspect", id = "admission-cancel" }))
    return state.phase == "failed" or state.phase == "cancelled"
  end)
  local state = assert(control:request({ action = "inspect", id = "admission-cancel" }))
  MiniTest.expect.equality(state.phase, "cancelled")
  MiniTest.expect.equality(state.admission, "cancelled")
  MiniTest.expect.equality(state.status, "disposed")
  MiniTest.expect.equality(children[1].disposed, true)
  MiniTest.expect.equality(state.error, nil)
  MiniTest.expect.equality(#children[1].prompts, 1)
  MiniTest.expect.equality(next(children[1].listeners), nil)
end

T["an observed completion wins over cancellation before its scheduled delivery"] = function()
  local control, children, _, ready = fixture()
  assert(control:request(request("complete-before-cancel")))
  wait_for(function()
    return #children == 1
  end)
  ready(1)
  wait_for(function()
    return #children[1].prompts == 1
  end)
  local child = children[1]
  child:emit("admission_settled", { turn_id = child.state.turn_id, result = "dispatched" })
  child:emit("chunk", { content = { type = "text", text = "completed result" } })
  child.state.status = "ready"
  child.complete({ stopReason = "end_turn" })
  -- A human may already have started another turn before scheduled delivery.
  child.state.current_turn, child.state.turn_id, child.state.status = 2, "human", "prompting"
  child:emit("admission_settled", { turn_id = "human", result = "dispatched" })
  child:emit("chunk", { content = { type = "text", text = "other result" } })
  assert(control:request({ action = "cancel", id = "complete-before-cancel" }))
  wait_for(function()
    local phase = assert(control:request({ action = "inspect", id = "complete-before-cancel" })).phase
    return phase == "completed" or phase == "cancelled"
  end)
  local state = assert(control:request({ action = "inspect", id = "complete-before-cancel", result = true }))
  MiniTest.expect.equality(state.phase, "completed")
  MiniTest.expect.equality(state.result, { text = "completed result", truncated = false })
  MiniTest.expect.equality({ state.current_turn, state.status, state.activity.sequence }, { 1, "ready", 1 })
  MiniTest.expect.equality(child.disposed, nil)
  MiniTest.expect.equality(child.cancelled, nil)
end

T["bounded result truncation preserves complete UTF-8 characters"] = function()
  local control, children, _, ready = fixture()
  assert(control:request(request("utf8-result")))
  wait_for(function()
    return #children == 1
  end)
  ready(1)
  wait_for(function()
    return #children[1].prompts == 1
  end)
  children[1]:emit("chunk", { content = { type = "text", text = "before dispatch" } })
  children[1]:emit("admission_settled", { result = "dispatched", turn_id = children[1].state.turn_id })
  local tail = string.rep("x", 8191)
  children[1]:emit("chunk", { content = { type = "text", text = "€" .. tail } })
  children[1].state.status = "ready"
  children[1].complete({ stopReason = "end_turn" })
  wait_for(function()
    return assert(control:request({ action = "inspect", id = "utf8-result" })).phase == "completed"
  end)
  local state = assert(control:request({ action = "inspect", id = "utf8-result", result = true }))
  MiniTest.expect.equality(state.result, { text = tail, truncated = true })
  MiniTest.expect.equality(state.activity.sequence, 1)
end

T["bounded failure truncation preserves complete UTF-8 characters"] = function()
  local control, children, _, ready = fixture()
  assert(control:request(request("utf8-failure")))
  wait_for(function()
    return #children == 1
  end)
  ready(1)
  wait_for(function()
    return #children[1].prompts == 1
  end)
  local prefix = string.rep("x", 1023)
  children[1].complete(nil, prefix .. "é")
  wait_for(function()
    return assert(control:request({ action = "inspect", id = "utf8-failure" })).phase == "failed"
  end)
  local state = assert(control:request({ action = "inspect", id = "utf8-failure" }))
  MiniTest.expect.equality(state.error, prefix)
end

T["delegation resolves Skill roots per child and retains explicit context under every policy"] = function()
  local root = nvim.fn.tempname()
  MiniTest.finally(function()
    nvim.fn.delete(root, "rf")
  end)
  for _, name in ipairs({ "alpha", "beta" }) do
    local dir = nvim.fs.joinpath(root, name, ".skills", name)
    assert(nvim.fn.mkdir(dir, "p") == 1)
    assert(nvim.fn.writefile({ "---", "name: " .. name, "description: Local", "---" }, dir .. "/SKILL.md") == 0)
  end
  assert(nvim.fn.mkdir(root .. "/empty/.skills", "p") == 1)
  for _, policy in ipairs({ "inject", "native", "off" }) do
    local control, children, _, ready = fixture(policy, { ".skills" })
    for index, name in ipairs({ "alpha", "beta", "empty" }) do
      local req = request("catalog-" .. index)
      req.cwd = root .. "/" .. name
      req.context = { { name = "brief", text = "explicit task context" } }
      assert(control:request(req))
      wait_for(function()
        return #children == index
      end)
      ready(index)
      wait_for(function()
        return #children[index].prompts == 1
      end)
      local sent = nvim.json.encode(children[index].prompts[1])
      for _, skill in ipairs({ "alpha", "beta" }) do
        local path = root .. "/" .. skill .. "/.skills/" .. skill .. "/SKILL.md"
        MiniTest.expect.equality(nvim.fn.count(sent, path), policy == "inject" and skill == name and 1 or 0)
      end
      assert(sent:find("explicit task context", 1, true))
    end
  end
end

T["status omits output, explicit result is bounded, completion releases observation"] = function()
  local control, children, _, ready = fixture()
  assert(control:request(request("result")))
  wait_for(function()
    return #children == 1
  end)
  ready(1)
  local child = children[1]
  wait_for(function()
    return #child.prompts == 1
  end)
  child.state.status = "waiting_permission"
  child:emit("admission_settled", { turn_id = child.state.turn_id, result = "dispatched" })
  child:emit("permission_requested", {})
  wait_for(function()
    return assert(control:request({ action = "inspect", id = "result" })).status == "waiting_permission"
  end)
  child:emit("chunk", { content = { type = "text", text = string.rep("x", 10000) .. "final answer" } })
  nvim.schedule(function()
    child.state.status = "ready"
    child.complete({ stopReason = "end_turn" })
  end)
  wait_for(function()
    return assert(control:request({ action = "inspect", id = "result" })).phase == "completed"
  end)
  local state = assert(control:request({ action = "inspect", id = "result" }))
  MiniTest.expect.equality(state.result, nil)
  MiniTest.expect.equality(state.admission, "dispatched")
  MiniTest.expect.equality(next(child.listeners), nil)
  state = assert(control:request({ action = "inspect", id = "result", result = true }))
  assert(#state.result.text <= 8192)
  assert(state.result.text:find("final answer", 1, true))
  MiniTest.expect.equality(state.result.truncated, true)
  MiniTest.expect.equality(child.disposed, nil)
end

T["invalid requests do not create children and missing identity is an error"] = function()
  local control, children = fixture()
  local req = request("invalid")
  req.extra = true
  local value, err = control:request(req)
  MiniTest.expect.equality(value, nil)
  assert(assert(err):find("extra", 1, true))
  req.extra = nil
  req.options = { { id = "model", value = "a" }, { id = "model", value = "b" } }
  value, err = control:request(req)
  MiniTest.expect.equality(value, nil)
  assert(assert(err):find("duplicate", 1, true))
  value, err = control:request({ action = "inspect", id = "missing" })
  MiniTest.expect.equality(value, nil)
  MiniTest.expect.equality(err, Control.NOT_RECEIVED)
  MiniTest.expect.equality(#children, 0)
end

T["a disposed controller answers known keys read-only and never acts again"] = function()
  local control, children, _, ready = fixture()
  local req = request("retired")
  req.timeout_ms = false
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  ready(1)
  wait_for(function()
    return #children[1].prompts == 1
  end)
  control:dispose()
  wait_for(function()
    return control.operations[req.id].terminal
  end)
  local retired = assert(control:request({ action = "inspect", id = req.id }))
  MiniTest.expect.equality(retired.phase, "cancelled")
  MiniTest.expect.equality(retired.error, Control.REREGISTERED)
  MiniTest.expect.equality(control:knows(req.id), true)
  retired.live, retired.activity = nil, nil -- Only inspect adds observations.
  MiniTest.expect.equality(control:request(req), retired)
  MiniTest.expect.equality(control:request({ action = "cancel", id = req.id }), retired)
  local value, err = control:request(request("new-after-dispose"))
  MiniTest.expect.equality(value, nil)
  MiniTest.expect.equality(err, "Session controls are disposed")
  MiniTest.expect.equality(control:knows("new-after-dispose"), false)
  MiniTest.expect.equality(#children, 1)
  MiniTest.expect.equality(#children[1].prompts, 1)
end

T["sparse Lua arrays cannot silently drop options or context"] = function()
  local control, children = fixture()
  for _, field in ipairs({ "options", "context" }) do
    local req = request("sparse-" .. field)
    local item = field == "options" and { id = "model", value = "b" } or { name = "brief", text = "context" }
    local entries = { item, item }
    entries[1] = nil
    entries[5] = item
    -- Lua's undefined length can equal the key count even with missing index 1.
    MiniTest.expect.equality(#entries, 2)
    req[field] = entries
    local value, err = control:request(req)
    MiniTest.expect.equality(value, nil)
    assert(assert(err):find("dense", 1, true))
  end
  MiniTest.expect.equality(#children, 0)
end

T["startup deadline disposes its child and ignores late readiness"] = function()
  local control, children = fixture()
  local req = request("startup-deadline")
  req.timeout_ms = 20
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  wait_for(function()
    return assert(control:request({ action = "inspect", id = req.id })).phase == "timed_out"
  end)
  MiniTest.expect.equality(assert(control:request({ action = "inspect", id = req.id })).status, "disposed")
  MiniTest.expect.equality(children[1].disposed, true)
  MiniTest.expect.equality(next(children[1].listeners), nil)
  children[1].ready(children[1])
  nvim.wait(20, function()
    return false
  end)
  MiniTest.expect.equality(#children[1].prompts, 0)
  MiniTest.expect.equality(assert(control:request(req)).phase, "timed_out")
  MiniTest.expect.equality(#children, 1)
end

T["failed option starts release real Sessions, buffers and handlers on every retry"] = function()
  local plugin = require("louiselm")
  local Command = require("louiselm.ui.chat.command")
  local root = nvim.fn.getcwd()
  MiniTest.finally(function()
    Command.register()
    Command.configure(nil)
  end)
  assert(plugin.setup({
    agents = {
      mock = {
        provider = "test-service",
        command = nvim.v.progpath,
        args = {
          "--headless",
          "--noplugin",
          "-i",
          "NONE",
          "--cmd",
          "set runtimepath^=" .. nvim.fn.fnameescape(root),
          "-u",
          root .. "/tests/mock/init.lua",
          "-c",
          "lua require('louiselm.dev.mock_agent').run({config_options={{id='model',name='Model',type='select',currentValue='small',options={{name='Small',value='small'}}}}})",
        },
      },
    },
  }))
  local baseline_buffers, baseline_handlers
  for index = 1, 3 do
    local req = request("real-invalid-" .. index)
    req.cwd = root
    req.timeout_ms = false
    req.options = { { id = "model", value = "not-advertised" } }
    assert(plugin.session_control(req))
    assert(nvim.wait(10000, function()
      return assert(plugin.session_control({ action = "inspect", id = req.id })).phase == "failed"
    end, 10))
    local state = assert(plugin.session_control({ action = "inspect", id = req.id }))
    MiniTest.expect.equality(state.error, "config option value is not available")
    MiniTest.expect.equality(state.status, "disposed")
    assert(state.buffer == nil or not nvim.api.nvim_buf_is_valid(state.buffer))
    MiniTest.expect.equality(require("louiselm.session").exit_verdict(), {})
    MiniTest.expect.equality(assert(plugin.session_control({ action = "discover", agent = "mock" })).sessions, {})
    state.live, state.activity = nil, nil -- Only inspect adds observations.
    MiniTest.expect.equality(plugin.session_control({ action = "cancel", id = req.id }), state)
    MiniTest.expect.equality(plugin.session_control(req), state)
    if index == 1 then
      baseline_buffers = nvim.api.nvim_list_bufs()
      baseline_handlers = #nvim.api.nvim_get_autocmds({})
    else
      MiniTest.expect.equality(nvim.api.nvim_list_bufs(), baseline_buffers)
      MiniTest.expect.equality(#nvim.api.nvim_get_autocmds({}), baseline_handlers)
    end
  end
end

T["unlimited operations allocate no deadline and still release their observers"] = function()
  for _, ending in ipairs({ "complete", "cancel", "dispose" }) do
    local control, children, _, ready = fixture()
    local req = request("unlimited-" .. ending)
    req.timeout_ms = false
    assert(control:request(req))
    MiniTest.expect.equality(control.operations[req.id].timer, nil)
    wait_for(function()
      return #children == 1
    end)
    ready(1)
    wait_for(function()
      return #children[1].prompts == 1
    end)
    if ending == "complete" then
      children[1].state.status = "ready"
      children[1].complete({ stopReason = "end_turn" })
    elseif ending == "cancel" then
      assert(control:request({ action = "cancel", id = req.id }))
    else
      control:dispose()
    end
    wait_for(function()
      return control.operations[req.id].terminal
    end)
    MiniTest.expect.equality(next(children[1].listeners), nil)
    MiniTest.expect.equality(control.operations[req.id].timer, nil)
    MiniTest.expect.equality(
      control.operations[req.id].snapshot.phase,
      ending == "complete" and "completed" or "cancelled"
    )
  end
end

T["omitted deadlines remain finite and malformed deadlines create nothing"] = function()
  local control, children = fixture()
  for _, timeout in ipairs({ true, 0, -1, 1.5, 3600001, "unlimited" }) do
    local req = request("invalid-deadline")
    req.timeout_ms = timeout
    local state, err = control:request(req)
    MiniTest.expect.equality(state, nil)
    assert(assert(err):find("timeout_ms", 1, true))
  end
  MiniTest.expect.equality(control.count, 0)
  MiniTest.expect.equality(#children, 0)
  assert(control:request(request("default-deadline")))
  assert(control.operations["default-deadline"].timer ~= nil)
end

T["running deadline retains the reason and final child status without replay"] = function()
  -- Observed: codex/01a13881-37a8-7c93-a011-777c7ab3edc4, operation
  -- 01a1387a-b795-7113-b3a2-c6f6b5a54465:next-1, timeout_ms=3600000.
  -- Proxy sessions/<ACP id>/log.jsonl:2565 exits at 04:42:34.210Z.
  -- The controller said timed_out/status=prompting; its chat showed Unavailable.
  local control, children, _, ready = fixture()
  local req = request("running-deadline")
  req.timeout_ms = 100
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  ready(1)
  wait_for(function()
    return #children[1].prompts == 1
  end)
  local child = children[1]
  child.state.status = "prompting"
  child:emit("admission_settled", { result = "dispatched" })
  wait_for(function()
    return assert(control:request({ action = "inspect", id = req.id })).phase == "timed_out"
  end)
  local snapshot = assert(control:request({ action = "inspect", id = req.id }))
  MiniTest.expect.equality(snapshot.status, "disposed")
  MiniTest.expect.equality(child:inspect().disposal_reason, "Timed out after 100 ms")
  MiniTest.expect.equality(snapshot.error, "Timed out after 100 ms")
  child.complete({ stopReason = "end_turn" })
  assert(control:request(req))
  MiniTest.expect.equality(#children, 1)
  MiniTest.expect.equality(#child.prompts, 1)
  MiniTest.expect.equality(assert(control:request({ action = "inspect", id = req.id })).phase, "timed_out")
end

T["controller disposal prevents an already queued option acknowledgment from sending"] = function()
  local control, children, _, ready = fixture()
  local req = request("dispose-queued")
  req.options = { { id = "model", value = "b" } }
  assert(control:request(req))
  wait_for(function()
    return #children == 1
  end)
  ready(1, options("a"))
  wait_for(function()
    return #children[1].changes == 1
  end)
  acknowledge(children[1], 1, options("b"))
  control:dispose()
  nvim.wait(20, function()
    return false
  end)
  MiniTest.expect.equality(children[1].disposed, true)
  MiniTest.expect.equality(next(children[1].listeners), nil)
  MiniTest.expect.equality(#children[1].prompts, 0)
end

T["configured entrypoint runs two real mock children without changing the current draft"] = function()
  local plugin = require("louiselm")
  local Command = require("louiselm.ui.chat.command")
  local root = nvim.fn.getcwd()
  MiniTest.finally(function()
    Command.register()
    Command.configure(nil)
  end)
  assert(plugin.setup({
    agents = {
      mock = {
        provider = "test-service",
        command = nvim.v.progpath,
        args = {
          "--headless",
          "--noplugin",
          "-i",
          "NONE",
          "--cmd",
          "set runtimepath^=" .. nvim.fn.fnameescape(root),
          "-u",
          root .. "/tests/mock/init.lua",
          "-c",
          "lua require('louiselm.dev.mock_agent').run()",
        },
      },
    },
  }))
  local parent = nvim.api.nvim_create_buf(true, false)
  MiniTest.finally(function()
    if nvim.api.nvim_buf_is_valid(parent) then
      nvim.api.nvim_buf_delete(parent, { force = true })
    end
  end)
  nvim.api.nvim_set_current_buf(parent)
  nvim.api.nvim_buf_set_lines(parent, 0, -1, false, { "human draft stays here" })
  local first, second = request("real-first"), request("real-second")
  first.timeout_ms = false
  first.cwd, second.cwd = root, root .. "/tests"
  assert(plugin.session_control(first))
  assert(plugin.session_control(second))
  local completed = nvim.wait(10000, function()
    local one = assert(plugin.session_control({ action = "inspect", id = first.id }))
    local two = assert(plugin.session_control({ action = "inspect", id = second.id }))
    return one.phase == "completed" and two.phase == "completed"
  end, 10)
  assert(completed, "real child operations did not complete: " .. nvim.inspect({
    first = plugin.session_control({ action = "inspect", id = first.id }),
    second = plugin.session_control({ action = "inspect", id = second.id }),
  }))
  for _, req in ipairs({ first, second }) do
    local state = assert(plugin.session_control({ action = "inspect", id = req.id, result = true }))
    MiniTest.expect.equality(state.admission, "dispatched")
    MiniTest.expect.equality(state.result.text, req.prompt)
    -- Separate mock processes deliberately advertise the same mock-session-1.
    MiniTest.expect.equality(state.live, { state = "unavailable" })
    local lines = nvim.api.nvim_buf_get_lines(state.buffer, 0, -1, false)
    local count = 0
    for _, line in ipairs(lines) do
      if line == "> " .. req.prompt then
        count = count + 1
      end
    end
    MiniTest.expect.equality(count, 1)
  end
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), parent)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(parent, 0, -1, false), { "human draft stays here" })
  -- Replaces the per-registration ledger (louiselm-ungwb): records outlive
  -- re-registration read-only, so an exact retry never relaunches a child.
  local before = assert(plugin.session_control({ action = "inspect", id = first.id }))
  Command.register()
  local retired = assert(plugin.session_control({ action = "inspect", id = first.id }))
  MiniTest.expect.equality(retired.session_id, before.session_id)
  MiniTest.expect.equality(retired.phase, "completed")
  MiniTest.expect.equality(assert(plugin.session_control(first)).session_id, before.session_id)
  first.prompt = "a different request"
  local conflict, conflict_error = plugin.session_control(first)
  MiniTest.expect.equality(conflict, nil)
  MiniTest.expect.equality(conflict_error, "operation id already has a different request")
  local missing, err = plugin.session_control({ action = "inspect", id = "never-sent" })
  MiniTest.expect.equality(missing, nil)
  MiniTest.expect.equality(err, Control.NOT_RECEIVED)
end

return T
