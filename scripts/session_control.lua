-- Data-only RPC client. Waiting happens here, never in the hosting editor.
---@diagnostic disable-next-line: undefined-global -- Executed by Neovim's -l entrypoint.
local nvim = vim
local MAX_INPUT = 1024 * 1024
-- The worker reports its own deadline; the supervisor waits this much longer so
-- a definite worker answer is never cut off by an equal outer deadline.
local REPORT_GRACE_MS = 5000
local RPC_TIMEOUT_MS = 5000
local MAX_SILENCE_MS = 10 * 60 * 1000
local RETRY_PAUSE_MS = 20000
local BUSY = "editor did not answer in time; its main loop is busy (an open prompt or long command blocks it)"
local RESEND = "inspect this original ID, or resend the identical request, which never launches twice"
local USAGE =
  "usage: session-control comparison | grade ID pass|fail | start FILE|- | followup FILE|- | withdraw ID ACP_SESSION_ID | resume FILE|- | batch|resume-batch FILE|- [--timeout-ms N] | discover [AGENT [SESSION [OPTION]]] | inspect ID [--result] | cancel ID | watch ID [--timeout-ms N] | wait ID [ID...] [--timeout-ms N | --unlimited] [--follow] [--result]"

---@param value table? Nil sends only a heartbeat to the supervisor.
local function emit(value)
  -- A closed supervisor pipe also ends an unlimited wait.
  if not io.stdout:write(value and nvim.json.encode(value) or "", "\n") or not io.stdout:flush() then
    os.exit(1)
  end
end

---@param message string
local function fail(message)
  emit({ error = message })
  os.exit(1)
end

---@param path string
---@return table? request
---@return string? error_message
local function read_request(path)
  local stream = io.stdin
  if path ~= "-" then
    local stat = nvim.uv.fs_stat(path)
    if stat == nil or stat.type ~= "file" then
      return nil, "request requires a readable JSON file or '-' for stdin"
    end
    if stat.size > MAX_INPUT then
      return nil, "request exceeds 1 MiB"
    end
    local opened, open_error = io.open(path, "rb")
    if opened == nil then
      return nil, open_error ~= nil and "could not open request file" or "request file is unavailable"
    end
    stream = opened
  end
  local data, read_error = stream:read(MAX_INPUT + 1)
  if path ~= "-" then
    local closed, close_error = stream:close()
    if not closed then
      return nil, close_error ~= nil and "could not close request file" or "request file close failed"
    end
  end
  if read_error ~= nil then
    return nil, "could not read request JSON"
  end
  if data == nil or #data > MAX_INPUT then
    return nil, data == nil and "request JSON is empty" or "request exceeds 1 MiB"
  end
  local decoded, request = pcall(nvim.json.decode, data)
  if not decoded or type(request) ~= "table" or not data:match("^%s*{") then
    return nil, "request must be a JSON object"
  end
  return request
end

local arguments = {}
for _, value in ipairs(arg) do
  arguments[#arguments + 1] = value
end
if arguments[1] == "--" then
  table.remove(arguments, 1)
end
local rpc_worker = arguments[1] == "--rpc-worker"
if rpc_worker then
  table.remove(arguments, 1)
end
local action, target = arguments[1], arguments[2]
local socket = nvim.env.NVIM
local comparison = action == "comparison" and #arguments == 1

local function trial(prices)
  nvim.opt.runtimepath:prepend(nvim.fs.dirname(nvim.fs.dirname(nvim.fs.abspath(arg[0]))))
  local path = nvim.fs.joinpath(require("louiselm.paths").state(), "usage")
  local store, err = require("louiselm.session.recording").new(path, function() end)
  if not store then
    return fail(err and err.message or "comparison store unavailable")
  end
  local done = false
  local function result(row, failure)
    if not row then
      return fail(failure.message)
    end
    emit(row)
    done = true
  end
  if action == "grade" then
    store:grade_comparison(target, arguments[3], result)
  else
    store:comparison_report(result, prices)
  end
  if not nvim.wait(15000, function()
    return done
  end) then
    fail("comparison result unknown; inspect the report before retrying")
  end
end

if (action == "grade" and #arguments == 3) or (comparison and (not socket or socket == "")) then
  return trial()
end
if not comparison and action ~= "discover" and (target == nil or target == "") then
  return fail(USAGE)
end
local request
local watch_timeout = 60000
local wait_ids ---@type string[]?
local wait_follow = false
local wait_result ---@type boolean?
local wait_timeout ---@type integer?
local batch_requests
local is_batch = action == "batch" or action == "resume-batch"
local is_file = action == "followup" or action == "start" or action == "resume" or is_batch
if is_file and (#arguments == 2 or (is_batch and #arguments == 4 and arguments[3] == "--timeout-ms")) then
  local request_error
  request, request_error = read_request(target)
  if request == nil then
    return fail(request_error or "request JSON is unavailable")
  end
  -- Keep protected assignments off shared RPC, even with an older owner.
  if is_batch or (action == "start" and request.require_protection ~= nil) then
    nvim.opt.runtimepath:prepend(nvim.fs.dirname(nvim.fs.dirname(nvim.fs.abspath(arg[0]))))
  end
  if not is_batch then
    if request.action ~= nil and request.action ~= action then
      return fail(action .. " request action must be '" .. action .. "'")
    end
    request.action = action
    if action == "start" and request.require_protection ~= nil then
      return fail(require("louiselm.ui.session_control").validate(request) or "protected start unavailable")
    end
  else
    -- Only this disposable client loads the installed pure manifest validator.
    local batch = require("louiselm.ui.session_batch")
    batch_requests, request_error = (action == "batch" and batch.expand or batch.expand_resume)(request)
    if not batch_requests then
      return fail(request_error or "invalid batch manifest")
    end
    if not rpc_worker and request.branch then
      local branch = nvim
        .system({ "git", "-C", request.cwd, "symbolic-ref", "--quiet", "--short", "HEAD" }, { text = true })
        :wait(5000)
      if branch.code ~= 0 or branch.stdout:gsub("\n$", "") ~= request.branch then
        return fail("branch assertion failed; no Sessions started and no branch switched")
      end
    end
  end
elseif comparison then
  request = { action = "discover", comparison_prices = true }
elseif action == "discover" and #arguments <= 4 then
  request = { action = "discover", agent = target, session_id = arguments[3], option_id = arguments[4] }
elseif action == "inspect" and (#arguments == 2 or (#arguments == 3 and arguments[3] == "--result")) then
  request = { action = "inspect", id = target, result = arguments[3] ~= nil and true or nil }
elseif action == "withdraw" and (#arguments == 2 or #arguments == 3) then
  request = { action = action, id = target, acp_session_id = arguments[3] }
elseif action == "cancel" and #arguments == 2 then
  request = { action = action, id = target }
elseif action == "wait" then
  wait_ids = {}
  local seen, unlimited = {}, false
  local index = 2
  while index <= #arguments do
    local value = arguments[index]
    if value == "--result" and not wait_result then
      wait_result = true
    elseif value == "--follow" and not wait_follow then
      wait_follow = true
    elseif value == "--unlimited" and not unlimited and not wait_timeout then
      unlimited = true
    elseif value == "--timeout-ms" and not unlimited and not wait_timeout then
      index = index + 1
      local raw = arguments[index] or ""
      local ms = raw:match("^%d+$") and tonumber(raw) or nil
      if not ms or ms < 1 or ms > 2147483647 then
        return fail("wait timeout must be an integer from 1 to 2147483647 milliseconds")
      end
      wait_timeout = math.floor(ms)
    elseif value == "" or value:match("^%-%-") or seen[value] then
      return fail(USAGE)
    else
      seen[value] = true
      wait_ids[#wait_ids + 1] = value
    end
    index = index + 1
  end
  if #wait_ids == 0 then
    return fail(USAGE)
  end
  if not unlimited then
    wait_timeout = wait_timeout or 60000
  end
elseif action == "watch" and (#arguments == 2 or (#arguments == 4 and arguments[3] == "--timeout-ms")) then
  request = { action = "inspect", id = target }
else
  return fail(USAGE)
end
if action == "watch" or is_batch then
  if arguments[4] ~= nil then
    local timeout = arguments[4]:match("^%d+$") and tonumber(arguments[4]) or nil
    if timeout == nil or timeout < 1 or timeout > 60000 then
      return fail(action .. " timeout must be an integer from 1 to 60000 milliseconds")
    end
    watch_timeout = math.floor(timeout)
  end
end

local function now_ms()
  return nvim.uv.hrtime() / 1000000
end

local function wait_failed(row)
  return row.error ~= nil or row.phase == "failed" or row.phase == "timed_out"
end

local terminal = { completed = true, failed = true, cancelled = true, timed_out = true }
local function following(row)
  return wait_follow and row.phase ~= nil and not terminal[row.phase]
end

if socket == nil or socket == "" then
  fail("NVIM must name the hosting editor's RPC socket")
end

if not rpc_worker then
  -- rpcrequest does not service deadline callbacks while the remote editor is
  -- blocked. Bound this disposable RPC client from a separate Neovim process.
  local command = { nvim.v.progpath }
  if wait_ids then
    -- A killed reader cannot remove its own listener. Keep it in the
    -- supervisor's private temp directory, even if killed during startup.
    nvim.list_extend(command, { "--listen", nvim.fn.tempname() })
  end
  nvim.list_extend(command, {
    "--headless",
    "--noplugin",
    "-i",
    "NONE",
    "-u",
    "NONE",
    "-l",
    arg[0],
    "--",
    "--rpc-worker",
  })
  local partial, output_error, emitted = "", nil, false
  local worker_failure ---@type string?
  local received_ids = {}
  local last_blockers = {}
  local last_reply = now_ms()
  local deadline = wait_timeout and last_reply + wait_timeout
  local failed = false
  local options = {
    stdin = is_file and nvim.json.encode(request) or nil,
    -- vim.system otherwise replaces NVIM with this client's own address.
    env = { NVIM = socket },
    stdout = function(err, data)
      if err ~= nil then
        output_error = err
      elseif data ~= nil then
        partial = partial .. data
        while true do
          local newline = partial:find("\n", 1, true)
          if newline == nil then
            break
          end
          local line = partial:sub(1, newline)
          local forward = true
          if wait_ids and line == "\n" then
            -- A quiet inspection completed. Only the watchdog needs to know.
            last_reply = now_ms()
            forward = false
          elseif is_batch or wait_ids then
            local decoded, record = pcall(nvim.json.decode, line)
            if decoded and type(record) == "table" and type(record.id) == "string" then
              last_reply = now_ms()
              if following(record) then
                -- Keep decisions distinct from final replies, even across a busy-editor retry.
                forward = record.blockers ~= nil and not nvim.deep_equal(last_blockers[record.id], record.blockers)
                last_blockers[record.id] = record.blockers
              else
                received_ids[record.id] = true
                failed = failed or wait_failed(record)
              end
            elseif decoded and type(record) == "table" and type(record.error) == "string" then
              -- Every editor reply carries an ID, so an ID-less error precedes contact.
              worker_failure = record.error
              forward = false
            else
              output_error = decoded and type(record) == "table" and record.error or "invalid worker response"
              forward = false
            end
          end
          if forward then
            io.stdout:write(line)
            io.stdout:flush()
            emitted = true
          end
          partial = partial:sub(newline + 1)
        end
      end
    end,
    stderr = false,
  }
  if wait_ids then
    local function inspect_pending(ids)
      local cmd = nvim.list_slice(command)
      cmd[#cmd + 1] = "wait"
      nvim.list_extend(cmd, ids)
      if wait_follow then
        cmd[#cmd + 1] = "--follow"
      end
      if wait_result then
        cmd[#cmd + 1] = "--result"
      end
      -- A new reader gets a fresh request deadline. Only an editor reply
      -- (including a quiet one) resets the silence limit.
      local started, finished = now_ms(), false
      local process = nvim.system(cmd, options, function()
        finished = true
      end)
      while not finished do
        local request_limit = math.max(started, last_reply) + RPC_TIMEOUT_MS
        local remaining = math.ceil(math.min(request_limit, deadline or last_reply + MAX_SILENCE_MS) - now_ms())
        if remaining <= 0 then
          break
        end
        local _, reason = nvim.wait(remaining, function()
          return finished
        end)
        if reason == -2 then
          worker_failure = "wait interrupted; child unchanged"
          break
        end
      end
      -- wait(0) alone gives an unresponsive reader two more seconds to
      -- handle SIGTERM. Stop only our disposable inspect client at expiry.
      local expired = not finished and not process:is_closing()
      if expired then
        process:kill(9)
      end
      local result = process:wait(0)
      return expired and 124 or result.code
    end

    local pending = wait_ids
    local code
    repeat
      partial = ""
      code = inspect_pending(pending)
      local missing = {}
      for _, id in ipairs(pending) do
        if not received_ids[id] then
          missing[#missing + 1] = id
        end
      end
      pending = missing
      if code ~= 124 or deadline or worker_failure or output_error or #pending == 0 then
        break
      end
      -- A blocked Neovim queues even disconnected clients. Retry once
      -- immediately, then keep below its 33 queued connections in ten minutes.
      local silence = now_ms() - last_reply
      if silence >= 2 * RPC_TIMEOUT_MS and silence < MAX_SILENCE_MS then
        local pause = math.min(RETRY_PAUSE_MS, math.ceil(MAX_SILENCE_MS - silence))
        local _, reason = nvim.wait(pause, function()
          return nvim.uv.fs_stat(socket) == nil
        end, 250)
        if reason == -2 then
          worker_failure = "wait interrupted; child unchanged"
          break
        end
      end
    until now_ms() >= last_reply + MAX_SILENCE_MS

    local reason = worker_failure or "wait worker ended without a response"
    if code == 124 and not worker_failure then
      reason = deadline and now_ms() >= deadline and "wait deadline reached; child unchanged" or BUSY
    end
    for _, id in ipairs(pending) do
      emit({ id = id, outcome = "unknown", error = reason })
    end
    os.exit((failed or #pending > 0 or output_error ~= nil or partial ~= "" or code ~= 0) and 1 or 0)
  end
  nvim.list_extend(command, is_file and { action, "-" } or arguments)
  if is_batch then
    nvim.list_extend(command, { "--timeout-ms", tostring(watch_timeout) })
  end
  local process = nvim.system(command, options)
  local result = process:wait(
    comparison and 15000 + REPORT_GRACE_MS
      or action == "watch" and watch_timeout
      or is_batch and watch_timeout + REPORT_GRACE_MS
      or RPC_TIMEOUT_MS
  )
  if batch_requests then
    local missing = false
    for index, child in ipairs(batch_requests) do
      if not received_ids[child.id] then
        missing = true
        if worker_failure ~= nil then
          emit({
            id = child.id,
            issue = request.tasks and request.tasks[index].issue or nil,
            error = "batch stopped before contacting the editor: "
              .. worker_failure
              .. "; nothing started; rerun the identical manifest after fixing the cause",
          })
        else
          emit({
            id = child.id,
            issue = request.tasks and request.tasks[index].issue or nil,
            outcome = "unknown",
            error = (result.code == 124 and BUSY or "batch worker ended without a response")
              .. "; a sent start may still run when the editor is free; "
              .. RESEND,
          })
        end
      end
    end
    os.exit((missing or output_error ~= nil or partial ~= "" or result.code ~= 0) and 1 or 0)
  end
  if result.code == 124 then
    if action == "watch" then
      emit({
        id = request.id,
        outcome = "unknown",
        error = "watch deadline reached; current state unknown; child unchanged",
      })
    elseif action == "start" or action == "resume" then
      emit({
        id = request.id,
        outcome = "unknown",
        error = BUSY .. "; this " .. action .. " may still run when the editor is free; " .. RESEND,
      })
    elseif action == "followup" or action == "withdraw" then
      emit({
        id = request.id,
        outcome = "unknown",
        error = BUSY .. "; inspect the original action, never replay uncertain delivery",
      })
    elseif action == "cancel" then
      emit({
        id = request.id,
        outcome = "unknown",
        error = BUSY .. "; this cancel may still apply when the editor is free; inspect this original ID",
      })
    else
      emit({ id = request.id, error = BUSY .. "; read-only request, nothing changed; try again" })
    end
    os.exit(1)
  end
  if output_error ~= nil or not emitted or partial ~= "" then
    fail("Session control client failed before returning a complete response")
  end
  os.exit(result.code == 0 and 0 or 1)
end

local connected, channel = pcall(nvim.fn.sockconnect, "pipe", socket, { rpc = true })
if not connected or type(channel) ~= "number" or channel <= 0 then
  fail("could not connect to the editor in NVIM")
end

-- Fixed source: every caller-controlled byte travels in the RPC argument list.
local remote = [[
local loaded, api = pcall(require, "louiselm")
if not loaded or type(api) ~= "table" or type(api.session_control) ~= "function" then
  return { error = "configured Session controls are unavailable; update LouiseLM in the editor" }
end
local snapshot, err = api.session_control(...)
return { snapshot = snapshot, error = err }
]]

---@param input table
---@return table snapshot
local function inspect_or_apply(input)
  local received, reply = pcall(nvim.rpcrequest, channel, "nvim_exec_lua", remote, { input })
  if not received then
    return {
      id = input.id,
      outcome = "unknown",
      error = "editor request failed; inspect this operation ID before retrying",
    }
  end
  if type(reply) ~= "table" then
    return { id = input.id, outcome = "unknown", error = "editor returned an invalid Session control response" }
  end
  if type(reply.error) == "string" then
    return { id = input.id, error = reply.error }
  end
  if type(reply.snapshot) ~= "table" then
    return { id = input.id, outcome = "unknown", error = "editor returned no Session control snapshot" }
  end
  return reply.snapshot
end

-- Settlement belongs to the original operation. A later turn can already
-- be blocked on the same Session when we first observe this receipt.
---@param id string
---@return table? row Nil for a quiet inspection in plain wait mode.
local function wait_row(id)
  local state = inspect_or_apply({ action = "inspect", id = id, result = wait_result })
  if state.id ~= id or type(state.phase) ~= "string" then
    return { id = id, outcome = "unknown", error = state.error or "invalid inspection response" }
  end

  local blockers
  if not terminal[state.phase] then
    if state.phase == "pending" then
      blockers = { approval = true }
    elseif state.live and state.live.state == "waiting" then
      blockers = state.live.blockers
    elseif state.status == "waiting_permission" then
      blockers = { permission = true }
    elseif wait_follow then
      -- Identify quiet replies so the supervisor can notice a decision clearing.
      return { id = id, phase = state.phase }
    else
      return nil
    end
  end
  return {
    id = id,
    phase = state.phase,
    comparison = state.comparison,
    session_id = state.session_id,
    acp_session_id = state.acp_session_id,
    turn_id = state.turn_id,
    admission = state.admission,
    delivery = state.delivery,
    blockers = blockers,
    stop_reason = state.stop_reason,
    outcome = blockers and "blocked" or nil,
    error = state.error,
    result = wait_result and (not wait_follow or terminal[state.phase]) and state.result or nil,
  }
end

if wait_ids then
  local pending, failed = wait_ids, false
  while #pending > 0 do
    local active = {}
    for _, id in ipairs(pending) do
      local row = wait_row(id)
      emit(row)
      if not row or following(row) then
        active[#active + 1] = id
      else
        failed = failed or wait_failed(row)
      end
    end
    pending = active
    if #pending > 0 then
      nvim.wait(250, function()
        return false
      end, 250)
    end
  end
  nvim.fn.chanclose(channel)
  os.exit(failed and 1 or 0)
end

if batch_requests then
  if request.coordination then
    -- A single owner call reserves the entire review. Human deliberation has no CLI deadline.
    local reply = inspect_or_apply({ action = "batch", manifest = request })
    local failed = false
    for index, child in ipairs(batch_requests) do
      local row = reply[index]
      if type(row) ~= "table" or row.id ~= child.id then
        row = {
          id = child.id,
          error = reply.error or "missing batch receipt; inspect this original ID",
          outcome = reply.outcome or (not reply.error and "unknown" or nil),
        }
      end
      row.issue = request.tasks[index].issue
      emit(row)
      failed = failed
        or row.error ~= nil
        or row.phase == "cancelled"
        or row.phase == "failed"
        or row.phase == "timed_out"
        or row.delivery == "uncertain"
    end
    nvim.fn.chanclose(channel)
    os.exit(failed and 1 or 0)
  end
  local pending, failed = {}, false
  local deadline = nvim.uv.hrtime() / 1000000 + watch_timeout
  local function observe(index, snapshot)
    if snapshot.error or terminal[snapshot.phase] or snapshot.admission == "dispatched" then
      snapshot.issue = request.tasks and request.tasks[index].issue or nil
      emit(snapshot)
      pending[index] = nil
      failed = failed
        or snapshot.error ~= nil
        or snapshot.phase == "failed"
        or snapshot.phase == "timed_out"
        or snapshot.phase == "cancelled"
    else
      pending[index] = snapshot
    end
  end
  for index, child in ipairs(batch_requests) do
    if nvim.uv.hrtime() / 1000000 >= deadline then
      emit({
        id = child.id,
        issue = request.tasks and request.tasks[index].issue or nil,
        error = "batch deadline reached before this start was sent; nothing started; rerun the identical manifest",
      })
      failed = true
    else
      observe(index, inspect_or_apply(child))
    end
  end
  while next(pending) do
    local remaining = math.ceil(deadline - nvim.uv.hrtime() / 1000000)
    if remaining <= 0 then
      for index, child in ipairs(batch_requests) do
        if pending[index] then
          emit({
            id = child.id,
            issue = request.tasks and request.tasks[index].issue or nil,
            outcome = "unknown",
            error = (
              action == "resume-batch"
                and "batch deadline reached before resume was confirmed; the load may still complete; "
              or "batch deadline reached before dispatch was confirmed; child unchanged; "
            ) .. "inspect or watch this original ID",
          })
        end
      end
      failed = true
      break
    end
    for index, child in ipairs(batch_requests) do
      if pending[index] then
        observe(index, inspect_or_apply({ action = "inspect", id = child.id }))
      end
    end
    remaining = math.ceil(deadline - nvim.uv.hrtime() / 1000000)
    if next(pending) and remaining > 0 then
      nvim.wait(math.min(250, remaining), function()
        return false
      end, math.min(250, remaining))
    end
  end
  nvim.fn.chanclose(channel)
  os.exit(failed and 1 or 0)
end

if action ~= "watch" then
  local snapshot = inspect_or_apply(request)
  nvim.fn.chanclose(channel)
  if comparison and not snapshot.error then
    return trial(snapshot.comparison_prices)
  end
  emit(snapshot)
  os.exit(snapshot.error and 1 or 0)
end

local deadline = nvim.uv.hrtime() / 1000000 + watch_timeout
local previous, last_activity_ms
while true do
  local remaining = math.ceil(deadline - nvim.uv.hrtime() / 1000000)
  if remaining <= 0 then
    emit({
      id = request.id,
      outcome = "unknown",
      error = "watch deadline reached; current state unknown; child unchanged",
    })
    os.exit(1)
  end
  local snapshot = inspect_or_apply(request)
  if snapshot.error then
    emit(snapshot)
    os.exit(1)
  end
  local now = nvim.uv.hrtime() / 1000000
  local changed = not previous
    or snapshot.revision ~= previous.revision
    or not nvim.deep_equal(snapshot.live, previous.live)
    or terminal[snapshot.phase]
  local progress = snapshot.activity
    and previous
    and previous.activity
    and snapshot.activity.sequence ~= previous.activity.sequence
  if changed or (progress and (not last_activity_ms or now - last_activity_ms >= 5000)) then
    emit(snapshot)
    previous = snapshot
    if not changed then
      last_activity_ms = now
    end
  end
  if terminal[snapshot.phase] then
    nvim.fn.chanclose(channel)
    os.exit((snapshot.phase == "failed" or snapshot.phase == "timed_out") and 1 or 0)
  end
  remaining = math.ceil(deadline - nvim.uv.hrtime() / 1000000)
  if remaining > 0 then
    nvim.wait(math.min(250, remaining), function()
      return false
    end, math.min(250, remaining))
  end
end
