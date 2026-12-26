---One non-yielding check of a registered phone admission gate.

---@diagnostic disable-next-line: undefined-global -- Neovim owns the socket handles.
local nvim = vim
local BootClock = require("louiselm.phone_control.boot_clock")
local ProcessIdentity = require("louiselm.phone_control.process_identity")
local InteractionPayload = require("louiselm.phone_control.interaction_payload")
local Projection = require("louiselm.phone_control.projection")
local M = {}
local Gate = {}
Gate.__index = Gate

local function hex_id(value)
  return type(value) == "string" and #value == 32 and value:match("^[0-9a-f]+$") ~= nil
end

local function id_bytes(value)
  if not hex_id(value) or value == string.rep("0", 32) then
    return nil
  end
  return (value:gsub("..", function(pair)
    return string.char(tonumber(pair, 16))
  end))
end

local function queue_payload(queue)
  if type(queue) ~= "table" then
    return nil
  end
  if queue.action == 8 then
    return string.char(1)
  end
  local id = id_bytes(queue.id)
  if id == nil then
    return nil
  end
  if queue.action == 5 then
    return string.char(1) .. id
  end
  if
    queue.action == 6
    and type(queue.position) == "number"
    and queue.position % 1 == 0
    and queue.position >= 1
    and queue.position <= 65535
  then
    return string.char(1) .. id .. string.char(math.floor(queue.position / 256), queue.position % 256)
  end
  if
    queue.action == 7
    and type(queue.text) == "string"
    and #queue.text > 0
    and #queue.text <= 4095
    and not queue.text:find("\0", 1, true)
  then
    return string.char(1) .. id .. queue.text
  end
end

local function write(self, stream, bytes)
  local ok, count, cause = pcall(nvim.uv.try_write, stream, bytes)
  if not ok then
    self.error = count
    return false
  end
  if count ~= #bytes then
    self.error = cause or "incomplete witness"
    return false
  end
  return true
end

local function consume(self)
  if
    self.gate ~= nil
    and (not write(self, self.gate, self.gate_witness) or not ProcessIdentity.alive(self.guard_process))
  then
    return false
  end
  if not write(self, self.controller, self.controller_witness) or not ProcessIdentity.alive(self.receiver_process) then
    return false
  end
  local now = BootClock.sample(self.clock)
  return now ~= nil and BootClock.within(self.started, now, self.remaining_ms)
end

local function answer_binding(answer, digest)
  if
    type(answer) ~= "table"
    or type(answer.subject) ~= "string"
    or answer.subject == ""
    or type(answer.sequence) ~= "number"
    or answer.sequence < 1
    or answer.sequence > 9007199254740991
    or answer.sequence % 1 ~= 0
    or type(answer.payload) ~= "string"
    or nvim.fn.sha256(answer.payload) ~= digest
  then
    return nil
  end
  local decoded = InteractionPayload.decode(answer.payload)
  if
    decoded == nil
    or decoded.sequence ~= answer.sequence
    or (decoded.option_index ~= nil and answer.option_index ~= decoded.option_index)
    or (decoded.response ~= nil and answer.option_index ~= answer.payload)
  then
    return nil
  end
  return { subject = answer.subject, sequence = answer.sequence, option_index = answer.option_index }
end

---Bind a one-use gate to the registered receiver connection itself.
---The clock starts before the fresh receiver round trip. The receiver cuts this
---same socket before authority invalidation becomes durable.
---@param options table Exact operation, connection, Session and clock.
---@return table? gate
---@return string? error_message
local function registered_connection(options)
  if
    type(options) ~= "table"
    or type(options.controller) ~= "userdata"
    or type(options.receiver_process) ~= "table"
    or type(options.clock) ~= "table"
    or type(options.started) ~= "table"
    or type(options.remaining_ms) ~= "number"
    or options.remaining_ms <= 0
    or options.remaining_ms > 5000
    or options.remaining_ms % 1 ~= 0
    or not hex_id(options.controller_id)
    or not hex_id(options.operation_id)
    or not hex_id(options.gate_id)
    or type(options.payload_hash) ~= "string"
    or #options.payload_hash ~= 64
    or options.payload_hash:match("^[0-9a-f]+$") == nil
  then
    return nil, "unavailable"
  end
  local witness = nvim.json.encode({
    v = 2,
    type = "gate_use",
    controller_id = options.controller_id,
    operation_id = options.operation_id,
    gate_id = options.gate_id,
  }) .. "\n"
  return {
    controller = options.controller,
    receiver_process = options.receiver_process,
    payload_hash = options.payload_hash,
    operation_id = options.operation_id,
    clock = options.clock,
    started = { namespace = options.started.namespace, centiseconds = options.started.centiseconds },
    remaining_ms = options.remaining_ms,
    controller_witness = witness,
    used = false,
  }
end

---Bind a registered gate to an existing Session and revision.
---@param options table Original receiver, clock, Session and payload.
---@return table? gate
---@return string? error_message
function M.registered(options)
  local gate, err = registered_connection(options)
  if
    gate == nil
    or type(options.session) ~= "table"
    or type(options.projection) ~= "table"
    or type(options.expected_revision) ~= "number"
    or options.expected_revision <= 0
    or options.expected_revision > 9007199254740991
    or options.expected_revision % 1 ~= 0
  then
    return nil, err or "unavailable"
  end
  local answer = options.answer and answer_binding(options.answer, options.payload_hash) or nil
  if options.answer ~= nil and answer == nil then
    return nil, "unavailable"
  end
  local stop = options.stop_turn_id
  if stop ~= nil then
    if not hex_id(stop) or stop == string.rep("0", 32) or answer ~= nil then
      return nil, "unavailable"
    end
    local bytes = stop:gsub("..", function(pair)
      return string.char(tonumber(pair, 16))
    end)
    if nvim.fn.sha256(string.char(1) .. bytes) ~= options.payload_hash then
      return nil, "unavailable"
    end
  end
  local replacement = options.replacement
  if replacement ~= nil then
    local target = type(replacement) == "table" and id_bytes(replacement.target) or nil
    local payload
    if target ~= nil and type(replacement.text) == "string" and #replacement.text > 0 and #replacement.text <= 4079 then
      payload = string.char(1) .. target .. replacement.text
    elseif target ~= nil then
      local entry = id_bytes(replacement.entry)
      local operation = id_bytes(replacement.operation)
      if entry ~= nil and operation ~= nil then
        payload = string.char(1) .. target .. entry .. operation
      end
    end
    if
      stop ~= nil
      or answer ~= nil
      or payload == nil
      or payload:find("\0", 18, true) and replacement.text ~= nil
      or nvim.fn.sha256(payload) ~= options.payload_hash
    then
      return nil, "unavailable"
    end
  end
  local setting = options.setting
  if setting ~= nil then
    if
      type(setting) ~= "table"
      or type(setting.option_index) ~= "number"
      or setting.option_index < 1
      or setting.option_index > 3
      or setting.option_index % 1 ~= 0
      or type(setting.choice_index) ~= "number"
      or setting.choice_index < 1
      or setting.choice_index > 50
      or setting.choice_index % 1 ~= 0
      or answer ~= nil
      or stop ~= nil
      or replacement ~= nil
      or nvim.fn.sha256(string.char(1, setting.option_index, setting.choice_index)) ~= options.payload_hash
    then
      return nil, "unavailable"
    end
    setting = { option_index = setting.option_index, choice_index = setting.choice_index }
  end
  local queue = options.queue
  if queue ~= nil then
    local payload = queue_payload(queue)
    if
      answer ~= nil
      or stop ~= nil
      or replacement ~= nil
      or setting ~= nil
      or payload == nil
      or nvim.fn.sha256(payload) ~= options.payload_hash
    then
      return nil, "unavailable"
    end
    queue = nvim.deepcopy(queue)
  end
  if options.closing then
    if answer or stop or replacement or setting or queue or nvim.fn.sha256(string.char(1)) ~= options.payload_hash then
      return nil, "unavailable"
    end
    gate.closing = true
  end
  gate.session, gate.projection, gate.expected_revision, gate.answer =
    options.session, options.projection, options.expected_revision, answer
  gate.stop_turn_id = stop
  gate.replacement = replacement
  gate.setting = setting
  gate.queue = queue
  return setmetatable(gate, Gate), nil
end

---Bind a registered gate to one prospective Session and reviewed project.
---@param options table Original receiver, clock, registry and signed selection.
---@return table? gate
---@return string? error_message
function M.registered_create(options)
  local gate, err = registered_connection(options)
  if
    gate == nil
    or type(options.registry) ~= "table"
    or not hex_id(options.subject_id)
    or options.subject_id == string.rep("0", 32)
    or type(options.project) ~= "string"
    or type(options.agent) ~= "string"
    or type(options.payload) ~= "string"
    or nvim.fn.sha256(options.payload) ~= options.payload_hash
  then
    return nil, err or "unavailable"
  end
  gate.registry, gate.subject_id, gate.project, gate.agent, gate.payload =
    options.registry, options.subject_id, options.project, options.agent, options.payload
  return setmetatable(gate, Gate), nil
end

---Bind a receiver-issued gate for a previously admitted phone queue entry.
function M.registered_queued(options)
  local gate, err = registered_connection(options)
  if gate == nil or type(options.session) ~= "table" or type(options.origin) ~= "table" then
    return nil, err or "unavailable"
  end
  gate.session = options.session
  gate.queue_origin = nvim.deepcopy(options.origin)
  return setmetatable(gate, Gate), nil
end

---Consume the exact queued-entry gate immediately before the ACP transport write.
function M.check_queued(gate, session, entry)
  if type(gate) ~= "table" or getmetatable(gate) ~= Gate or gate.used then
    return false
  end
  gate.used = true
  return type(entry) == "table"
    and gate.session == session
    and gate.operation_id == entry.id
    and nvim.deep_equal(gate.queue_origin, entry.phone_origin)
    and consume(gate)
end

---Consume a creation gate at the registry construction boundary.
---@param gate table
---@param registry table
---@param subject_id string
---@param project string
---@param agent string
---@param payload string
---@return boolean valid
function M.check_create(gate, registry, subject_id, project, agent, payload)
  if type(gate) ~= "table" or getmetatable(gate) ~= Gate or gate.used then
    return false
  end
  gate.used = true
  return gate.registry == registry
    and gate.subject_id == subject_id
    and gate.project == project
    and gate.agent == agent
    and gate.payload == payload
    and nvim.fn.sha256(payload) == gate.payload_hash
    and consume(gate)
end

---Consume only a gate created by this module, without invoking caller callbacks.
---@param gate table
---@param session table Exact native Session bound during registration.
---@param text string Exact phone text bound to the signed payload.
---@return boolean valid
function M.check(gate, session, text)
  if type(gate) ~= "table" or getmetatable(gate) ~= Gate or gate.used then
    return false
  end
  gate.used = true
  return not gate.closing
    and gate.answer == nil
    and gate.stop_turn_id == nil
    and gate.replacement == nil
    and gate.setting == nil
    and gate.queue == nil
    and gate.session == session
    and rawget(gate.projection, "revision") == gate.expected_revision
    and type(text) == "string"
    and #text >= 1
    and #text <= 4095
    and text:find("\0", 1, true) == nil
    and nvim.fn.sha256(string.char(1) .. text) == gate.payload_hash
    and consume(gate)
end

---Consume a signed queue mutation at its serialized revision boundary.
function M.check_queue(gate, session, queue, revision)
  if type(gate) ~= "table" or getmetatable(gate) ~= Gate or gate.used then
    return false
  end
  gate.used = true
  local payload = queue_payload(queue)
  return gate.session == session
    and gate.queue ~= nil
    and revision == gate.expected_revision
    and nvim.deep_equal(gate.queue, queue)
    and payload ~= nil
    and nvim.fn.sha256(payload) == gate.payload_hash
    and consume(gate)
end

---Consume the gate for one frozen phone Stop-and-send reservation.
function M.check_stop_and_send(gate, session, target, text, operation)
  if type(gate) ~= "table" or getmetatable(gate) ~= Gate or gate.used then
    return false
  end
  gate.used = true
  local replacement = gate.replacement
  return replacement ~= nil
    and replacement.target == target
    and replacement.text == text
    and gate.operation_id == operation
    and gate.session == session
    and rawget(gate.projection, "revision") == gate.expected_revision
    and consume(gate)
end

---Bind the second gate before queue preparation changes the page revision.
function M.prepare_replacement(gate, session, target, entry, operation)
  if type(gate) ~= "table" or getmetatable(gate) ~= Gate or gate.used or gate.prepared then
    return false
  end
  local replacement = gate.replacement
  local valid = replacement ~= nil
    and replacement.target == target
    and replacement.entry == entry
    and replacement.operation == operation
    and replacement.text == nil
    and gate.session == session
    and rawget(gate.projection, "revision") == gate.expected_revision
  gate.prepared = valid
  return valid
end

---Consume current phone authority at the replacement's transport boundary.
function M.check_replacement(gate, session, target, entry, operation)
  if type(gate) ~= "table" or getmetatable(gate) ~= Gate or gate.used or not gate.prepared then
    return false
  end
  gate.used = true
  local replacement = gate.replacement
  return gate.session == session
    and replacement.target == target
    and replacement.entry == entry
    and replacement.operation == operation
    and consume(gate)
end

---Prepare a setting change at the reviewed revision before entering configuring state.
function M.prepare_setting(gate, session, id, value)
  if type(gate) ~= "table" or getmetatable(gate) ~= Gate or gate.used or gate.prepared then
    return false
  end
  local setting, state = gate.setting, session.state
  if
    setting == nil
    or gate.session ~= session
    or type(state) ~= "table"
    or state.status ~= "ready"
    or gate.expected_revision >= 9007199254740991
    or rawget(gate.projection, "revision") ~= gate.expected_revision
  then
    return false
  end
  local selected = Projection.setting_selection(state.config_options, setting.option_index, setting.choice_index)
  if selected == nil or selected.id ~= id or selected.value ~= value then
    return false
  end
  for _, option in ipairs(state.config_options) do
    if option.id == id and option.current_value == value then
      return false
    end
  end
  gate.prepared = nvim.deepcopy(state.config_options)
  return true
end

---Consume current authority immediately before writing the exact ACP option request.
function M.check_setting(gate, session, id, value)
  if type(gate) ~= "table" or getmetatable(gate) ~= Gate or gate.used or type(gate.prepared) ~= "table" then
    return false
  end
  gate.used = true
  local state = session.state
  local selected = Projection.setting_selection(gate.prepared, gate.setting.option_index, gate.setting.choice_index)
  return gate.session == session
    and type(state) == "table"
    and state.status == "configuring"
    and rawget(gate.projection, "revision") == gate.expected_revision + 1
    and nvim.deep_equal(gate.prepared, state.config_options)
    and selected ~= nil
    and selected.id == id
    and selected.value == value
    and consume(gate)
end

---Consume the signed Stop gate at the exact native turn boundary.
---@param gate table
---@param session table
---@param turn_id string
---@return boolean valid
function M.check_stop(gate, session, turn_id)
  if type(gate) ~= "table" or getmetatable(gate) ~= Gate or gate.used then
    return false
  end
  gate.used = true
  return gate.stop_turn_id ~= nil
    and gate.stop_turn_id == turn_id
    and gate.session == session
    and rawget(gate.projection, "revision") == gate.expected_revision
    and consume(gate)
end

---Consume a Close gate once, immediately before Session Disposal.
---The owner compares the reviewed work, requests and queue in the same step.
---@param gate table
---@param session table
---@return boolean valid
function M.check_close(gate, session)
  if type(gate) ~= "table" or getmetatable(gate) ~= Gate or gate.used then
    return false
  end
  gate.used = true
  return gate.closing == true and gate.session == session and consume(gate)
end

---Consume the signed Answer gate at the native response boundary.
---@param gate table
---@param session table
---@param subject string
---@param revision integer
---@param sequence integer
---@param option_index integer|string Choice index or exact structured payload.
---@return boolean valid
function M.check_answer(gate, session, subject, revision, sequence, option_index)
  if type(gate) ~= "table" or getmetatable(gate) ~= Gate or gate.used then
    return false
  end
  gate.used = true
  local answer = gate.answer
  return answer ~= nil
    and gate.session == session
    and rawget(gate.projection, "revision") == gate.expected_revision
    and revision == gate.expected_revision
    and answer.subject == subject
    and answer.sequence == sequence
    and answer.option_index == option_index
    and consume(gate)
end

---Create a one-use check for the exact registered gate and original connection.
---Both process descriptors must already be bound to fresh replies from their
---respective peers; the clock start precedes the fresh receiver round trip.
---The caller owns every handle and closes the gate after the native transition.
---@param options table Exact operation, peers, clock and remaining lease bound.
---@return table? gate
---@return string? error_message
function M.new(options)
  if
    type(options) ~= "table"
    or type(options.gate) ~= "userdata"
    or type(options.controller) ~= "userdata"
    or options.gate == options.controller
    or type(options.guard_process) ~= "table"
    or type(options.receiver_process) ~= "table"
    or type(options.clock) ~= "table"
    or type(options.started) ~= "table"
    or type(options.session) ~= "table"
    or type(options.projection) ~= "table"
    or type(options.expected_revision) ~= "number"
    or options.expected_revision <= 0
    or options.expected_revision > 9007199254740991
    or options.expected_revision % 1 ~= 0
    or type(options.remaining_ms) ~= "number"
    or options.remaining_ms <= 0
    or options.remaining_ms > 5000
    or options.remaining_ms % 1 ~= 0
    or not hex_id(options.controller_id)
    or not hex_id(options.operation_id)
    or not hex_id(options.gate_id)
    or type(options.payload_hash) ~= "string"
    or #options.payload_hash ~= 64
    or options.payload_hash:match("^[0-9a-f]+$") == nil
  then
    return nil, "unavailable"
  end
  local witness = {
    v = 2,
    type = "gate_use",
    controller_id = options.controller_id,
    operation_id = options.operation_id,
    gate_id = options.gate_id,
  }
  local gate_witness = nvim.json.encode(witness) .. "\n"
  witness.type = "action_witness"
  return setmetatable({
    gate = options.gate,
    controller = options.controller,
    guard_process = options.guard_process,
    receiver_process = options.receiver_process,
    session = options.session,
    projection = options.projection,
    expected_revision = options.expected_revision,
    payload_hash = options.payload_hash,
    clock = options.clock,
    started = { namespace = options.started.namespace, centiseconds = options.started.centiseconds },
    remaining_ms = options.remaining_ms,
    gate_witness = gate_witness,
    controller_witness = nvim.json.encode(witness) .. "\n",
    used = false,
  }, Gate),
    nil
end

return M
