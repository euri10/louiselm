---@class louiselm.dev.MockAgentOptions
---@field mode? "echo"|"static"|"permission"|"crash"|"hold" Response behavior. Defaults to echo.
---@field response? string Static response text.
---@field chunks? fun(): string? Iterator of text chunks to emit before the final response.
---@field crash_on? "initialize"|"session/new"|"session/load"|"session/prompt" Crash before handling a request.
---@field listed_session? string Advertise this saved Session during discovery.
---@field fail_session_load? boolean Respond to `session/load` with an ACP `RequestError.resourceNotFound`
---(-32002) instead of succeeding, while `initialize` still advertises `loadSession: true`. Models an Agent
---that advertises resume support but no longer has the requested session (evicted, expired, reinstalled).
---@field replay_user_message? string User text replayed as a `user_message_chunk` notification before the `session/load` response, modeling an agent launched with history replay.
---@field replay_reasoning? string Reasoning text replayed as an `agent_thought_chunk` notification before the `session/load` response, modeling an agent whose session history includes thinking blocks.
---@field available_commands? table[] Commands advertised via `available_commands_update` right after the session is created or loaded.
---@field generate_count? integer Number of `br create` invocations to attempt per prompt, through the Run's
---`br` shim on `PATH`. Composes with any mode: it models an Agent that produces work while answering, which is
---the only way a Run's generated-work budget is ever actually spent. The reply becomes a JSON summary of what
---was created and what refused it, so a caller can observe the budget stopping the loop.
---@field generate_title? string Title prefix for generated work. Defaults to `Generated`.
---@field recording_probe? string Test-only SQLite path. Reply with committed turn IDs visible when the prompt arrives.
---@field prompt_updates? table[] Ordered session/update notifications at prompt dispatch.
---@field replay_updates? table[] Ordered session/load updates from a captured structural fixture.
---@field usage? table Completed-turn ACP usage returned with each prompt result.
---@field config_options? table[] ACP configOptions advertised and independently mutable per mock Session.
---@field interaction_file? string Captured xAI JSON-RPC request to replay per prompt. Only request, Session and tool-call IDs change; replies are echoed as JSON. No Provider calls.

---@class louiselm.dev.MockAgentState
---@field initialized boolean
---@field next_session integer
---@field next_request integer
---@field sessions table<string, { cwd: string, config_options?: table[] }>
---@field pending_prompt? { id: louiselm.acp.JsonRpcId, session_id: string, text: string }
---@field pending_request? integer

local M = {}

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

local function write_message(message)
  io.stdout:write(nvim.json.encode(message) .. "\n")
  io.stdout:flush()
end

---@param id louiselm.acp.JsonRpcId
---@param result unknown
local function write_response(id, result)
  write_message({ jsonrpc = "2.0", id = id, result = result })
end

---@param id louiselm.acp.JsonRpcId|nil
---@param code integer
---@param message string
local function write_error(id, code, message)
  if id == nil then
    id = nvim.NIL
  end
  write_message({ jsonrpc = "2.0", id = id, error = { code = code, message = message } })
end

---@param method string
---@param params table
local function write_notification(method, params)
  write_message({ jsonrpc = "2.0", method = method, params = params })
end

---@param id integer
---@param params table
local function write_permission_request(id, params)
  write_message({ jsonrpc = "2.0", id = id, method = "session/request_permission", params = params })
end

---@param prompt table
---@return string
local function prompt_text(prompt)
  local first = prompt[1]
  if type(first) == "table" and type(first.text) == "string" then
    return first.text
  end
  return "mock response"
end

local function write_chunk(prompt, response)
  write_notification("session/update", {
    sessionId = prompt.session_id,
    update = {
      sessionUpdate = "agent_message_chunk",
      content = { type = "text", text = response },
    },
  })
end

---@param state louiselm.dev.MockAgentState
---@param prompt { id: louiselm.acp.JsonRpcId, session_id: string, text: string }
---@param response string
local function finish_prompt(state, prompt, response, usage)
  write_chunk(prompt, response)
  write_notification("session/update", {
    sessionId = prompt.session_id,
    update = { sessionUpdate = "turn_done", stopReason = "end_turn" },
  })
  write_response(prompt.id, { stopReason = "end_turn", usage = usage })
  state.pending_prompt = nil
end

---@param state louiselm.dev.MockAgentState
local function finish_cancelled_prompt(state)
  state.pending_request = nil
  local prompt = state.pending_prompt
  if prompt == nil then
    return
  end
  write_notification("session/update", {
    sessionId = prompt.session_id,
    update = { sessionUpdate = "turn_done", stopReason = "cancelled" },
  })
  write_response(prompt.id, { stopReason = "cancelled" })
  state.pending_prompt = nil
end

---@param options louiselm.dev.MockAgentOptions
---@param method string
local function should_crash(options, method)
  if options.mode == "crash" and method == "session/prompt" then
    return true
  end
  return options.crash_on == method
end

---Create bounded generated work through the Run's `br` shim.
---
---The shim is reached by name so the Run environment's `PATH` decides which
---broker answers, exactly as it does for a real Agent. Generation stops at the
---first refusal: a Run that has hit its ceiling must not keep trying, and the
---refusal is reported rather than swallowed so the caller can tell a budget
---Park from a broken broker.
---@param options louiselm.dev.MockAgentOptions
---@return string? summary JSON `{ created = string[], refused = string? }`.
local function generate_work(options)
  local count = options.generate_count
  if type(count) ~= "number" or count < 1 then
    return nil
  end
  local created = {}
  local refused
  for index = 1, count do
    local title = string.format("%s %d", options.generate_title or "Generated", index)
    local result = nvim.system({ "br", "create", "--title", title }, { text = true }):wait()
    if result.code ~= 0 then
      refused = nvim.trim(result.stderr)
      break
    end
    created[#created + 1] = nvim.trim(result.stdout)
  end
  return nvim.json.encode({ created = created, refused = refused })
end

---@param options louiselm.dev.MockAgentOptions
---@return string response
local function configured_response(options)
  if options.mode == "static" or options.mode == "permission" then
    return options.response or "mock response"
  end
  return ""
end

---@param message table
---@param state louiselm.dev.MockAgentState
---@param options louiselm.dev.MockAgentOptions
---@param interaction? louiselm.acp.JsonRpcRequest Captured request; lifecycle ordering is controlled by this double.
---@return boolean continue_loop
local function handle_message(message, state, options, interaction)
  if message.method == nil then
    if state.pending_request ~= nil and message.id == state.pending_request then
      state.pending_request = nil
      local prompt = state.pending_prompt
      if prompt ~= nil then
        local response = interaction
            and nvim.json.encode({ id = message.id, result = message.result, error = message.error })
          or configured_response(options)
        finish_prompt(state, prompt, response ~= "" and response or prompt.text, options.usage)
      end
    end
    return true
  end

  local method = message.method
  if type(method) ~= "string" or method == "" then
    write_error(message.id, -32600, "method must be a non-empty string")
    return true
  end
  -- Cancellation is the only supported notification; other notifications
  -- must not enter request validation or generate a response.
  if message.id == nil and method ~= "session/cancel" then
    return true
  end
  if should_crash(options, method) then
    os.exit(23)
  end

  if method == "initialize" then
    state.initialized = true
    write_response(message.id, {
      protocolVersion = 1,
      agentCapabilities = { loadSession = true, sessionCapabilities = { list = {} } },
    })
    return true
  end
  if not state.initialized then
    write_error(message.id, -32000, "mock agent is not initialized")
    return true
  end

  local params = message.params
  if type(params) ~= "table" then
    write_error(message.id, -32602, "params must be an object")
    return true
  end

  if method == "session/new" then
    local session_id = "mock-session-" .. state.next_session
    state.next_session = state.next_session + 1
    state.sessions[session_id] = {
      cwd = type(params.cwd) == "string" and params.cwd or nvim.fn.getcwd(),
      config_options = options.config_options and nvim.deepcopy(options.config_options) or nil,
    }
    write_response(message.id, { sessionId = session_id, configOptions = state.sessions[session_id].config_options })
    if options.available_commands ~= nil then
      write_notification("session/update", {
        sessionId = session_id,
        update = { sessionUpdate = "available_commands_update", availableCommands = options.available_commands },
      })
    end
    return true
  end

  if method == "session/load" then
    if type(params.sessionId) ~= "string" or params.sessionId == "" then
      write_error(message.id, -32602, "sessionId must be a non-empty string")
      return true
    end
    if options.fail_session_load then
      write_error(message.id, -32002, "Resource not found: " .. params.sessionId)
      return true
    end
    state.sessions[params.sessionId] = { cwd = type(params.cwd) == "string" and params.cwd or nvim.fn.getcwd() }
    for _, update in ipairs(options.replay_updates or {}) do
      write_notification("session/update", { sessionId = params.sessionId, update = update })
    end
    if options.replay_user_message ~= nil then
      write_notification("session/update", {
        sessionId = params.sessionId,
        update = {
          sessionUpdate = "user_message_chunk",
          content = { type = "text", text = options.replay_user_message },
        },
      })
    end
    if options.replay_reasoning ~= nil then
      write_notification("session/update", {
        sessionId = params.sessionId,
        update = {
          sessionUpdate = "agent_thought_chunk",
          content = { type = "text", text = options.replay_reasoning },
        },
      })
    end
    write_response(message.id, { sessionId = params.sessionId })
    if options.available_commands ~= nil then
      write_notification("session/update", {
        sessionId = params.sessionId,
        update = { sessionUpdate = "available_commands_update", availableCommands = options.available_commands },
      })
    end
    return true
  end

  if method == "session/list" then
    if type(params) ~= "table" or nvim.islist(params) then
      write_error(message.id, -32602, "Invalid params")
      return true
    end
    local sessions = {}
    local ids = {}
    for session_id in pairs(state.sessions) do
      ids[#ids + 1] = session_id
    end
    table.sort(ids)
    for _, session_id in ipairs(ids) do
      local session = state.sessions[session_id]
      if params.cwd == nil or params.cwd == session.cwd then
        sessions[#sessions + 1] = { sessionId = session_id, cwd = session.cwd, title = "Mock " .. session_id }
      end
    end
    write_response(message.id, { sessions = sessions })
    return true
  end

  if method == "session/set_config_option" then
    local session = state.sessions[params.sessionId]
    for _, option in ipairs(session and session.config_options or {}) do
      if option.id == params.configId then
        local valid = option.type == "boolean" and type(params.value) == "boolean"
        for _, choice in ipairs(option.options or {}) do
          valid = valid or choice.value == params.value
        end
        if not valid then
          write_error(message.id, -32602, "unsupported config value")
          return true
        end
        option.currentValue = params.value
        write_response(message.id, { configOptions = session.config_options })
        return true
      end
    end
    write_error(message.id, -32602, "unknown session or config option")
    return true
  end

  if method == "session/prompt" then
    if type(params.sessionId) ~= "string" or not state.sessions[params.sessionId] then
      write_error(message.id, -32602, "unknown sessionId")
      return true
    end
    if type(params.prompt) ~= "table" then
      write_error(message.id, -32602, "prompt must be an array")
      return true
    end
    if state.pending_prompt ~= nil then
      write_error(message.id, -32000, "mock agent already has an active prompt")
      return true
    end
    local prompt = {
      id = message.id,
      session_id = params.sessionId,
      text = prompt_text(params.prompt),
    }
    state.pending_prompt = prompt
    for _, update in ipairs(options.prompt_updates or {}) do
      write_notification("session/update", { sessionId = prompt.session_id, update = update })
    end
    if interaction ~= nil or options.mode == "permission" then
      state.pending_request = 1000 + state.next_request
      state.next_request = state.next_request + 1
    end
    if interaction ~= nil then
      local request = nvim.deepcopy(interaction)
      request.id = state.pending_request
      request.params.sessionId = prompt.session_id
      request.params.toolCallId = "mock-interaction-" .. state.pending_request
      write_message(request)
    elseif options.mode == "permission" then
      write_permission_request(state.pending_request, {
        sessionId = prompt.session_id,
        toolCall = {
          kind = "edit",
          title = "Edit mock file",
          rawInput = { path = "mock.txt", diff = "--- a/mock.txt\n+++ b/mock.txt\n@@ -1 +1 @@\n-old\n+new\n" },
        },
        options = {
          { optionId = "allow-once", kind = "allow_once", name = "Allow once" },
          { optionId = "reject", kind = "reject", name = "Reject" },
        },
      })
    elseif options.mode ~= "hold" then
      local generated = generate_work(options)
      local response = configured_response(options)
      if options.recording_probe ~= nil then
        -- The mock already has a blocking stdin loop. A separate SQLite reader
        -- here proves the real peer sees committed admission, not client memory.
        -- Dispatch observations can briefly lock the database after admission.
        local observed = nvim
          .system(
            { "sqlite3", "-cmd", ".timeout 1000", "-json", options.recording_probe, "SELECT id FROM turns ORDER BY id" },
            { text = true }
          )
          :wait()
        if observed.code ~= 0 then
          write_error(message.id, -32603, "mock could not read committed turns")
          state.pending_prompt = nil
          return true
        end
        response = observed.stdout
      end
      if options.chunks then
        for chunk in options.chunks do
          write_chunk(prompt, chunk)
        end
      end
      finish_prompt(state, prompt, generated or (response ~= "" and response or prompt.text), options.usage)
    end
    return true
  end

  if method == "session/cancel" then
    finish_cancelled_prompt(state)
    return true
  end

  write_error(message.id, -32601, "method not found")
  return true
end

---Run the mock ACP agent until stdin closes or the process is terminated.
---An invalid replay file emits a payload-free -32602 error and exits before initialization.
---@param options? louiselm.dev.MockAgentOptions Behavior overrides, primarily for direct development use.
---@return nil
function M.run(options)
  options = options or {}
  local interaction_file = options.interaction_file
  if interaction_file == nil then
    interaction_file = nvim.env.LOUISELM_MOCK_INTERACTION_FILE
  end
  local interaction
  if interaction_file ~= nil then
    local read_ok, request = pcall(function()
      return nvim.json.decode(table.concat(nvim.fn.readfile(interaction_file), "\n"))
    end)
    if
      not read_ok
      or type(request) ~= "table"
      or request.jsonrpc ~= "2.0"
      or (request.method ~= "_x.ai/ask_user_question" and request.method ~= "_x.ai/exit_plan_mode")
      or type(request.params) ~= "table"
      or nvim.islist(request.params)
    then
      write_error(nil, -32602, "invalid mock interaction fixture")
      return
    end
    interaction = request
  end
  local mode = options.mode or nvim.env.LOUISELM_MOCK_MODE or "echo"
  local response = options.response
  if response == nil then
    response = nvim.env.LOUISELM_MOCK_RESPONSE
  end
  local crash_on = options.crash_on or nvim.env.LOUISELM_MOCK_CRASH_ON
  local fail_session_load = options.fail_session_load
  if fail_session_load == nil then
    fail_session_load = nvim.env.LOUISELM_MOCK_FAIL_SESSION_LOAD ~= nil
  end
  local replay_user_message = options.replay_user_message or nvim.env.LOUISELM_MOCK_REPLAY_USER
  local replay_reasoning = options.replay_reasoning or nvim.env.LOUISELM_MOCK_REPLAY_REASONING
  local available_commands = options.available_commands
  if available_commands == nil and nvim.env.LOUISELM_MOCK_AVAILABLE_COMMANDS ~= nil then
    local decode_ok, decoded = pcall(nvim.json.decode, nvim.env.LOUISELM_MOCK_AVAILABLE_COMMANDS)
    if decode_ok then
      available_commands = decoded
    end
  end
  local generate_count = options.generate_count
  if generate_count == nil then
    generate_count = tonumber(nvim.env.LOUISELM_MOCK_GENERATE_COUNT)
  end
  local configured = {
    mode = mode,
    response = response,
    chunks = options.chunks,
    crash_on = crash_on,
    fail_session_load = fail_session_load,
    replay_user_message = replay_user_message,
    replay_reasoning = replay_reasoning,
    available_commands = available_commands,
    generate_count = generate_count,
    generate_title = options.generate_title or nvim.env.LOUISELM_MOCK_GENERATE_TITLE,
    recording_probe = options.recording_probe or nvim.env.LOUISELM_MOCK_RECORDING_PROBE,
    prompt_updates = options.prompt_updates,
    replay_updates = options.replay_updates,
    usage = options.usage,
    config_options = options.config_options,
  }
  local state = { initialized = false, next_session = 1, next_request = 1, sessions = {} }

  if options.listed_session then
    state.sessions[options.listed_session] = { cwd = nvim.fn.getcwd() }
  end

  while true do
    local line = io.read("*l")
    if line == nil then
      return
    end
    local call_ok, message = pcall(nvim.json.decode, line)
    if not call_ok or type(message) ~= "table" then
      write_error(nil, -32700, "invalid JSON")
    else
      handle_message(message, state, configured, interaction)
    end
  end
end

return M
