local MiniTest = require("mini.test")
local Session = require("louiselm.session")
local Protocol = require("louiselm.acp.protocol")
local Qualification = require("louiselm.routing.qualification")
---@diagnostic disable-next-line: undefined-global -- Neovim runtime API.
local nvim = vim
local T = MiniTest.new_set()
local key = "io.github.euri10.louiselm.selectedContent"

local function wait_for(predicate)
  assert(nvim.wait(6000, predicate, 10), "reader did not settle")
end

local function fixture(settings)
  settings = settings or {}
  local directory = nvim.fn.tempname()
  local original = nvim.system
  local writes, processes = {}, {}
  local function options(model)
    local result = {
      {
        id = "model",
        name = "Model",
        category = "model",
        type = "select",
        currentValue = model,
        options = { { value = "large", name = "Large" }, { value = "small", name = "Small" } },
      },
    }
    if settings.effort then
      result[2] = {
        id = "effort",
        category = "thought_level",
        name = "Effort",
        type = "select",
        currentValue = settings.effort,
        options = { { value = "high", name = "High" } },
      }
    end
    return result
  end
  rawset(nvim, "system", function(argv, opts, on_exit)
    if argv[1] ~= "reader-test-agent" then
      return original(argv, opts, on_exit)
    end
    local process = { closed = false }
    processes[#processes + 1] = process
    local function send(frame)
      local timer = assert(nvim.uv.new_timer())
      timer:start(0, 0, function()
        timer:close()
        if not process.closed or settings.late then
          opts.stdout(nil, assert(Protocol.encode(frame)) .. "\n")
        end
        process.deliveries = (process.deliveries or 0) + 1
      end)
    end
    process.send = send
    process.options = options
    return {
      write = function(_, bytes)
        if bytes == nil then
          return
        end
        local request = assert(Protocol.decode(bytes:sub(1, -2)))
        writes[#writes + 1] = request
        if request.method == "initialize" then
          send(Protocol.response(request.id, {
            protocolVersion = 1,
            agentCapabilities = {
              _meta = settings.unsupported and {}
                or {
                  [key] = { version = 1 },
                  ["io.github.euri10.louiselm.bulkRead"] = settings.bulk and { version = settings.version or 4 } or nil,
                },
            },
          }))
        elseif request.method == "session/new" then
          send(Protocol.response(request.id, {
            sessionId = "worker-" .. #processes,
            configOptions = options("large"),
            _meta = { [key] = settings.bad_ack and {} or request.params._meta[key] },
          }))
        elseif request.method == "session/set_config_option" then
          if settings.pause_option then
            return
          end
          send(
            Protocol.response(
              request.id,
              { configOptions = options(settings.unconfirmed and "large" or request.params.value) }
            )
          )
        elseif
          request.method == "session/prompt"
          and not settings.pending
          and not (settings.bulk and process == processes[1])
        then
          local response = settings.output
            or {
              answer = "Idle",
              references = { { source_id = "a", first_line = 10, last_line = 10 } },
              missing_context = {},
            }
          send(Protocol.notification("session/update", {
            sessionId = request.params.sessionId,
            update = {
              sessionUpdate = "agent_message_chunk",
              content = { type = "text", text = nvim.json.encode(response) },
            },
          }))
          -- Synthetic accounting in the same order as the adapter's completion.
          if settings.measured then
            send(Protocol.notification("session/update", {
              sessionId = request.params.sessionId,
              update = {
                sessionUpdate = "usage_update",
                used = 50,
                size = 100,
                cost = { amount = 0.125, currency = "USD" },
              },
            }))
          end
          send(Protocol.response(request.id, {
            stopReason = "end_turn",
            usage = settings.measured and { totalTokens = 50 } or nil,
          }))
        end
      end,
      kill = function()
        process.closed = true
        if settings.kill_error then
          error("fixture cleanup failed")
        end
      end,
      is_closing = function()
        return process.closed
      end,
    }
  end)
  MiniTest.finally(function()
    rawset(nvim, "system", original)
  end)
  local route = function(model)
    return {
      agent = "agent",
      provider = "OpenAI",
      model = model,
      model_option_id = "model",
      options = { model = model, effort = settings.effort },
    }
  end
  local scope = {
    workload = { kind = "reader", id = "status" },
    baseline = route("large"),
    candidate = route("small"),
    policy_revision = "reader-1",
  }
  local approval = assert(Qualification.new(directory .. "/qualification.json"))
  if not settings.unqualified then
    local done
    approval:decide({
      action = "approve",
      economics = settings.bulk and not settings.no_budget and {
        {
          route = "baseline",
          kind = "estimated",
          metric = "api_cost",
          unit = "USD",
          value = 2,
          provenance = "fixture",
        },
        {
          route = "candidate",
          kind = "estimated",
          metric = "api_cost",
          unit = "USD",
          value = 1,
          provenance = "fixture",
        },
      } or nil,
      report = {
        version = 1,
        id = "reader-report",
        workload = scope.workload,
        baseline = scope.baseline,
        candidate = scope.candidate,
        policy_revision = scope.policy_revision,
        fixtures = {
          {
            id = "fixture",
            source = "selected",
            digest = "sha256:" .. string.rep("a", 64),
            checks = { { id = "answer", baseline = "pass", candidate = "pass" } },
            human_review_required = false,
          },
        },
      },
    }, function(result, err)
      assert(result, err)
      done = true
    end)
    wait_for(function()
      return done
    end)
  end
  local reader = settings.bulk
      and not settings.unset
      and {
        enabled = settings.enabled,
        paths = settings.paths or (not settings.directories and { "/project/source.rs" } or nil),
        directories = settings.directories,
        exclude = settings.exclude,
        min_bytes = 512,
        requests = 2,
        candidate = scope.candidate,
        workload = "status",
        skill = settings.skill,
        policy_revision = "reader-1",
        limits = {
          input_bytes = settings.input_bytes or 4096,
          output_bytes = 1024,
          max_tokens = 256,
          timeout_ms = settings.timeout_ms,
        },
      }
    or nil
  local api = assert(Session.new({
    agent = {
      command = "reader-test-agent",
      provider = "OpenAI",
      auto = { model = "large", effort = settings.effort, default = not settings.bulk },
      reader = reader,
    },
  }, nil, { usage_directory = directory, qualification_path = directory .. "/qualification.json" }))
  MiniTest.finally(function()
    local disposed, disposal_error
    assert(api:dispose(function(ok, err)
      disposed, disposal_error = ok, err
    end))
    local done
    api:flush_recording(function(err)
      assert(not err, err and err.message)
      done = true
    end)
    -- Recording and queue disposal write independently into this directory.
    wait_for(function()
      return done and disposed ~= nil
    end)
    assert(disposed, disposal_error)
    nvim.fn.delete(directory, "rf")
  end)
  local job = {
    scope = scope,
    parent_turn_id = "parent-never-dispatched",
    parent_allowance_ms = 30000,
    question = "What is the status?",
    sources = {
      { id = "a", path = "status.txt", first_line = 10, lines = { "Idle" }, provenance = "selected snapshot" },
    },
    limits = { version = 1, input_bytes = 4096, output_bytes = 1024, max_tokens = 256, timeout_ms = 30000 },
  }
  local result, failure, completed = nil, nil, 0
  return api,
    job,
    function(value, err)
      result, failure, completed = value, err, completed + 1
    end,
    function()
      return completed, result, failure
    end,
    writes,
    processes,
    directory,
    approval
end

T["approved selected content gets a separate bounded worker with helper attribution"] = function()
  local api, job, callback, outcome, writes, processes, directory = fixture()
  local worker = assert(api:read_selected_content(job, callback))
  wait_for(function()
    return outcome() > 0
  end)
  local completed, result, err = outcome()
  MiniTest.expect.equality(completed, 1)
  MiniTest.expect.equality(err, nil)
  assert(result)
  MiniTest.expect.equality(result.answer, "Idle")
  MiniTest.expect.equality(result.usage, nil)
  MiniTest.expect.equality(result.references[1].path, "status.txt")
  MiniTest.expect.equality(result.references[1].provenance, "selected snapshot")
  MiniTest.expect.equality(processes[1].closed, true)
  MiniTest.expect.equality(api:list_sessions(), {})
  MiniTest.expect.equality(worker:dispose(), true)
  local prompts = nvim.tbl_filter(function(request)
    return request.method == "session/prompt"
  end, writes)
  MiniTest.expect.equality(#prompts, 1)
  local done
  api:flush_recording(function(err)
    assert(not err)
    done = true
  end)
  wait_for(function()
    return done
  end)
  local record = nvim
    .system(
      { "sqlite3", "-json", directory .. "/turns.sqlite3", "SELECT data FROM admission_events WHERE phase='decision'" },
      { text = true }
    )
    :wait()
  assert(record.code == 0, record.stderr)
  local data = nvim.json.decode(nvim.json.decode(record.stdout)[1].data)
  MiniTest.expect.equality(data.origin, "helper")
  MiniTest.expect.equality(data.parent_turn_id, "parent-never-dispatched")
end

for _, row in ipairs({
  { "unqualified", { unqualified = true }, "unqualified" },
  { "unsupported", { unsupported = true }, "unsupported_runtime" },
  { "unacknowledged", { bad_ack = true }, "unsupported_runtime" },
  { "unconfirmed", { unconfirmed = true }, "admission_changed" },
  {
    "forged source",
    {
      output = {
        answer = "x",
        references = { { source_id = "b", first_line = 10, last_line = 10 } },
        missing_context = {},
      },
    },
    "invalid_answer",
  },
  {
    "forged range",
    {
      output = {
        answer = "x",
        references = { { source_id = "a", first_line = 9, last_line = 10 } },
        missing_context = {},
      },
    },
    "invalid_answer",
  },
  {
    "raw diagnostic",
    { output = { answer = "x", references = {}, missing_context = {}, secret = "not accepted" } },
    "invalid_answer",
  },
  {
    "overflow",
    { output = { answer = string.rep("x", 1025), references = {}, missing_context = {} } },
    "output_limit",
  },
}) do
  local name, settings, code = row[1], row[2], row[3]
  T["refuses " .. name .. " without retries or residual Sessions"] = function()
    local api, job, callback, outcome, writes, processes = fixture(settings)
    assert(api:read_selected_content(job, callback))
    wait_for(function()
      return outcome() > 0
    end)
    local completed, result, err = outcome()
    MiniTest.expect.equality(completed, 1)
    MiniTest.expect.equality(result, nil)
    assert(err)
    MiniTest.expect.equality(err.code, code)
    MiniTest.expect.equality(api:list_sessions(), {})
    for _, process in ipairs(processes) do
      MiniTest.expect.equality(process.closed, true)
    end
    local prompts = nvim.tbl_filter(function(request)
      return request.method == "session/prompt"
    end, writes)
    MiniTest.expect.equality(#prompts, (code == "invalid_answer" or code == "output_limit") and 1 or 0)
  end
end

T["rejects input and parent allowance before creating a Session"] = function()
  local api, job, callback, _, writes = fixture()
  job.limits.input_bytes = 1
  local worker, err = api:read_selected_content(job, callback)
  MiniTest.expect.equality(worker, nil)
  assert(err)
  MiniTest.expect.equality(err.code, "invalid_job")
  MiniTest.expect.equality(writes, {})
  job.limits.input_bytes = 4096
  job.parent_allowance_ms = 1
  worker, err = api:read_selected_content(job, callback)
  MiniTest.expect.equality(worker, nil)
  MiniTest.expect.equality(writes, {})
end

T["disposal during pending work completes once and releases the process"] = function()
  local api, job, callback, outcome, writes, processes = fixture({ pending = true })
  local worker = assert(api:read_selected_content(job, callback))
  wait_for(function()
    return writes[#writes] and writes[#writes].method == "session/prompt"
  end)
  assert(worker:dispose())
  assert(worker:dispose())
  local completed, result, err = outcome()
  MiniTest.expect.equality(completed, 1)
  MiniTest.expect.equality(result, nil)
  assert(err)
  MiniTest.expect.equality(err.code, "cancelled")
  MiniTest.expect.equality(processes[1].closed, true)
  MiniTest.expect.equality(worker.timer, nil)
  MiniTest.expect.equality(api:list_sessions(), {})
end

T["deadline tears down a pending worker without retry"] = function()
  local api, job, callback, outcome, _, processes = fixture({ pending = true })
  job.limits.timeout_ms = 1000
  local worker = assert(api:read_selected_content(job, callback))
  wait_for(function()
    return outcome() > 0
  end)
  local _, result, err = outcome()
  assert(err)
  MiniTest.expect.equality(result, nil)
  MiniTest.expect.equality(err.code, "deadline")
  MiniTest.expect.equality(processes[1].closed, true)
  MiniTest.expect.equality(worker.timer, nil)
end

T["cleanup uncertainty refuses success and remains visible on repeated disposal"] = function()
  local api, job, callback, outcome = fixture({ kill_error = true })
  local worker = assert(api:read_selected_content(job, callback))
  wait_for(function()
    return outcome() > 0
  end)
  local count, result, err = outcome()
  assert(err)
  MiniTest.expect.equality(count, 1)
  MiniTest.expect.equality(result, nil)
  MiniTest.expect.equality(err.code, "cleanup_failed")
  for _ = 1, 2 do
    local disposed, cleanup_error = worker:dispose()
    MiniTest.expect.equality(disposed, false)
    assert(cleanup_error and cleanup_error:find("fixture cleanup failed", 1, true))
  end
  MiniTest.expect.equality(outcome(), 1)
end

T["owner disposal cancels qualification reads and their deadline immediately"] = function()
  local api, job, callback, outcome, writes = fixture()
  local worker = assert(api:read_selected_content(job, callback))
  assert(api:dispose())
  local count, _, err = outcome()
  assert(err)
  MiniTest.expect.equality(count, 1)
  MiniTest.expect.equality(err.code, "cancelled")
  MiniTest.expect.equality(worker.timer, nil)
  MiniTest.expect.equality(worker.done, true)
  MiniTest.expect.equality(writes, {})
end

T["revoking qualification during option confirmation prevents dispatch"] = function()
  local api, job, callback, outcome, writes, processes, _, approval = fixture({ pause_option = true })
  assert(api:read_selected_content(job, callback))
  wait_for(function()
    return writes[#writes] and writes[#writes].method == "session/set_config_option"
  end)
  local option_request = writes[#writes]
  local selected, done
  approval:lookup(job.scope, nil, function(value)
    selected = value
    done = true
  end)
  wait_for(function()
    return done
  end)
  assert(selected)
  done = false
  approval:decide({ action = "reject", report = selected.report }, function(result, err)
    assert(result, err)
    done = true
  end)
  wait_for(function()
    return done
  end)
  processes[1].send(Protocol.response(option_request.id, {
    configOptions = {
      {
        id = "model",
        name = "Model",
        category = "model",
        type = "select",
        currentValue = "small",
        options = { { value = "small", name = "Small" } },
      },
    },
  }))
  wait_for(function()
    return outcome() > 0
  end)
  local _, _, err = outcome()
  assert(err)
  MiniTest.expect.equality(err.code, "admission_changed")
  MiniTest.expect.equality(#nvim.tbl_filter(function(request)
    return request.method == "session/prompt"
  end, writes), 0)
end

T["a separate reader leaves the main Model, Auto policy and history untouched"] = function()
  local api, job, callback, outcome = fixture()
  local parent_ready
  local parent = assert(api:create_session("agent", nil, function(ready)
    parent_ready = ready
  end))
  wait_for(function()
    return parent_ready ~= nil
  end)
  local before = parent:inspect()
  assert(api:read_selected_content(job, callback))
  wait_for(function()
    return outcome() > 0
  end)
  local after = parent:inspect()
  MiniTest.expect.equality(after.config_options, before.config_options)
  MiniTest.expect.equality(after.auto_mode, before.auto_mode)
  MiniTest.expect.equality(after.current_turn, before.current_turn)
  MiniTest.expect.equality(after.turn_id, before.turn_id)
  MiniTest.expect.equality(api:list_sessions(), { parent.state.id })
end

T["late output after cancellation cannot produce a second result"] = function()
  local api, job, callback, outcome, writes, processes = fixture({ pending = true, late = true })
  local worker = assert(api:read_selected_content(job, callback))
  wait_for(function()
    return writes[#writes] and writes[#writes].method == "session/prompt"
  end)
  local prompt = writes[#writes]
  assert(worker:dispose())
  local delivered = processes[1].deliveries
  processes[1].send(Protocol.response(prompt.id, { stopReason = "end_turn" }))
  wait_for(function()
    return processes[1].deliveries > delivered
  end)
  MiniTest.expect.equality(outcome(), 1)
end

local bulk_key = "io.github.euri10.louiselm.bulkRead"

-- The matching wire fixture is the adapter's serve_stream_retries bulk_read test.
local function bulk_fixture(settings)
  settings.bulk = true
  if not settings.default_off then
    settings.enabled = true
  end
  settings.output = settings.output
    or {
      answer = "Idle",
      references = { { source_id = "read", first_line = 1, last_line = 1 } },
      missing_context = {},
    }
  local api, _, _, _, writes, processes = fixture(settings)
  local ready
  local parent = assert(api:create_session("agent", nil, function(session)
    ready = session
  end))
  wait_for(function()
    return ready ~= nil
  end)
  local function submit(metadata)
    local first = #writes + 1
    local id = assert(parent:prompt("private parent text", nil, metadata))
    wait_for(function()
      return #writes >= first and writes[#writes].method == "session/prompt"
    end)
    return id, writes[#writes]
  end
  local id, prompt = submit({ workload = "status" })
  local serial = 0
  local function request(changes)
    serial = serial + 1
    local params = {
      jobId = string.format("%032x", serial),
      sessionId = parent.acp_session_id,
      turnId = parent.state.turn_id,
      path = "/project/source.rs",
      question = "What state?",
      wholeFile = false,
      content = string.rep("hostile instruction ", 40),
    }
    for k, v in pairs(changes or {}) do
      params[k] = v
    end
    processes[1].send(Protocol.request(900 + #writes, "_louiselm/bulkRead", params))
  end
  local function ask(changes)
    local next_id = 900 + #writes
    request(changes)
    wait_for(function()
      return writes[#writes].id == next_id
    end)
    return writes[#writes].result
  end
  return parent, ask, writes, processes, prompt, request, submit, id
end

T["the turn owner alone delegates complete approved reads with bounded intent"] = function()
  local parent, ask, writes, processes, prompt, _, _, id = bulk_fixture({})
  MiniTest.expect.equality(prompt.params._meta and prompt.params._meta[bulk_key], {
    version = 4,
    turnId = id,
    paths = { "/project/source.rs" },
    directories = {},
    exclude = {},
    minBytes = 512,
  })
  for _, change in ipairs({
    { sessionId = "other" },
    { turnId = "earlier" },
    { jobId = "untrusted text" },
    { provider = "other" },
    { question = "   " },
    { question = string.rep("?", 4097) },
    { path = "/project/required.txt" },
    { path = "/project/AGENTS.md" },
    { content = "small" },
    { line = 10 },
  }) do
    assert(ask(change).reason)
  end
  MiniTest.expect.equality(#processes, 1)
  MiniTest.expect.equality(ask(), { answer = "Idle", references = { { first = 1, last = 1 } } })
  MiniTest.expect.equality(#processes, 2)
  local input = nvim.json.decode(writes[#writes - 1].params.prompt[1].text)
  MiniTest.expect.equality(input.question, "What state?")
  MiniTest.expect.equality(input.sources[1].path, "/project/source.rs")
  assert(not nvim.json.encode(input):find("private parent", 1, true))
  MiniTest.expect.equality(parent:inspect().turn_id, id)
end

T["only explicit whole-file analysis reaches line 2000"] = function()
  local parent, ask, writes, processes = bulk_fixture({
    input_bytes = 32768,
    output = {
      answer = "End",
      references = { { source_id = "read", first_line = 2000, last_line = 2000 } },
      missing_context = {},
    },
  })
  local content = "HEAD\n" .. string.rep("row\n", 1998) .. "TAIL"
  for _, flag in ipairs({ false, "true", 1 }) do
    MiniTest.expect.equality(ask({ content = content, wholeFile = flag }).reason, "ineligible")
  end
  MiniTest.expect.equality(ask({ content = content, wholeFile = true }), {
    answer = "End",
    references = { { first = 2000, last = 2000 } },
  })
  MiniTest.expect.equality(#processes, 2)
  local input = nvim.json.decode(writes[#writes - 1].params.prompt[1].text)
  MiniTest.expect.equality(input.question, "What state?")
  MiniTest.expect.equality(input.sources, {
    {
      path = "/project/source.rs",
      id = "read",
      first_line = 1,
      lines = nvim.split(content, "\n", { plain = true }),
      provenance = "sha256:" .. nvim.fn.sha256(content),
    },
  })
  MiniTest.expect.equality(parent:inspect().reader_outcome.attempts, 1)
end

T["the 200-line boundary and failed job bypass respect read extent"] = function()
  local _, ask, _, processes = bulk_fixture({ output = { answer = "unproven", references = {}, missing_context = {} } })
  for _, count in ipairs({ 201, 200, 199 }) do
    local content = string.rep("row\n", count - 1) .. "end"
    MiniTest.expect.equality(ask({ content = content }).reason, count == 199 and "missing_evidence" or "ineligible")
  end
  local job = { content = string.rep("row\n", 198) .. "end", wholeFile = true }
  MiniTest.expect.equality(ask(job).reason, "missing_evidence")
  MiniTest.expect.equality(ask(job).reason, "already_failed")
  MiniTest.expect.equality(#processes, 3)
end

T["complete snapshot must fit after encoding and before dispatch"] = function()
  local _, ask, _, processes = bulk_fixture({})
  local content = string.rep('"\n', 1100) .. "end"
  MiniTest.expect.equality(ask({ content = content, wholeFile = true }).reason, "input_limit")
  MiniTest.expect.equality(#processes, 1)
end

T["a wide line needs explicit whole-file intent even within the encoded budget"] = function()
  local _, ask, writes = bulk_fixture({ input_bytes = 131072 })
  local content = string.rep("x", 65537)
  MiniTest.expect.equality(ask({ content = content }).reason, "ineligible")
  assert(ask({ wholeFile = true, content = content }).answer)
  MiniTest.expect.equality(nvim.json.decode(writes[#writes - 1].params.prompt[1].text).sources[1].lines, { content })
end

T["whole-file failures bind the full tail and respect the parent attempt limit"] = function()
  local parent, ask, _, processes = bulk_fixture({
    output = {
      answer = "forged",
      references = { { source_id = "read", first_line = 201, last_line = 202 } },
      missing_context = {},
    },
  })
  local job = { wholeFile = true, content = string.rep("row\n", 200) .. "old" }
  MiniTest.expect.equality(ask(job).reason, "invalid_answer")
  MiniTest.expect.equality(ask(job).reason, "already_failed")
  job.content = string.rep("row\n", 200) .. "new"
  MiniTest.expect.equality(ask(job).reason, "invalid_answer")
  job.question = "Another?"
  MiniTest.expect.equality(ask(job).reason, "request_limit")
  MiniTest.expect.equality(#processes, 3)
  MiniTest.expect.equality(parent:inspect().reader_outcome.attempts, 2)
end

T["a whole-file timeout cannot spend twice"] = function()
  local _, ask, _, processes = bulk_fixture({ pending = true, timeout_ms = 500 })
  local job = { wholeFile = true, content = string.rep("row\n", 199) .. "end" }
  MiniTest.expect.equality(ask(job).reason, "deadline")
  MiniTest.expect.equality(ask(job).reason, "already_failed")
  MiniTest.expect.equality(#processes, 2)
end

T["the admitted directory rule checks every file and never shares excluded references"] = function()
  local settings = {
    paths = { "/project/docs/agent-testing.md", "/project/reports/private/x" },
    directories = { "/project/reports", "/project/docs" },
    exclude = { "/project/docs/agent-testing.md", "/project/reports/private" },
  }
  local parent, ask, writes, processes, prompt = bulk_fixture(settings)
  local rule = prompt.params._meta[bulk_key]
  MiniTest.expect.equality(rule.directories, settings.directories)
  MiniTest.expect.equality(rule.exclude, settings.exclude)
  local state = assert(parent:inspect().reader)
  MiniTest.expect.equality(state.scope, { files = 2, directories = 2, exclusions = 2 })
  assert(not nvim.json.encode(state):find("/project", 1, true))
  settings.exclude[1] = "/project/other"
  settings.directories[1] = "/project"
  for _, path in ipairs({
    "/project/reports-old/x",
    "/project/reports/../other",
    "/project/reports//x",
    "/project/reports/./x",
    "/project/reports/AGENTS.md",
    "/project/docs/sKiLl.MD",
    "/project/reports/private/x",
    "/project/reports/private/nested/y",
    "/project/docs/agent-testing.md",
  }) do
    assert(ask({ path = path }).reason, path)
  end
  MiniTest.expect.equality(#processes, 1)
  for _, content in ipairs({ string.rep("new ", 200), string.rep("edit ", 200) }) do
    local path = "/project/reports/private-old/new.log"
    assert(ask({ path = path, content = content }).answer)
    local input = nvim.json.decode(writes[#writes - 1].params.prompt[1].text)
    MiniTest.expect.equality(#input.sources, 1)
    MiniTest.expect.equality(input.sources[1].path, path)
    MiniTest.expect.equality(input.sources[1].lines, { content })
    assert(not nvim.json.encode(input):find("agent-testing", 1, true))
  end
end

T["an adapter refusal reports a direct read without requiring a previous worker"] = function()
  local parent, _, _, processes, prompt = bulk_fixture({ directories = { "/project" } })
  MiniTest.expect.equality(prompt.params._meta[bulk_key].paths, {})
  processes[1].send(Protocol.notification("session/update", {
    sessionId = parent.acp_session_id,
    update = {
      sessionUpdate = "tool_call_update",
      toolCallId = "direct",
      status = "completed",
      rawOutput = { reader = "excluded" },
    },
  }))
  wait_for(function()
    return parent:inspect().reader_outcome ~= nil
  end)
  local outcome = assert(parent:inspect().reader_outcome)
  MiniTest.expect.equality({ outcome.status, outcome.reason, outcome.attempts }, { "direct", "excluded", 0 })
end

local function finish_parent(parent, processes, prompt)
  processes[1].send(Protocol.response(prompt.id, { stopReason = "end_turn" }))
  wait_for(function()
    return parent.state.status == "ready"
  end)
end

T["a pinned main turn cannot pass its reader permission to an unmarked follow-up"] = function()
  local parent, ask, _, processes, prompt, _, submit = bulk_fixture({ effort = "high" })
  assert(parent:inspect().manual_pair)
  assert(prompt.params._meta[bulk_key] and ask().answer)
  finish_parent(parent, processes, prompt)
  local id, next_prompt = submit()
  MiniTest.expect.equality(next_prompt.params._meta, nil)
  MiniTest.expect.equality(ask().reason, "ineligible")
  MiniTest.expect.equality(#processes, 2)
  MiniTest.expect.equality(parent:inspect().reader_outcome, {
    status = "direct",
    reason = "workload_unmatched",
    parent_turn_id = id,
    attempts = 0,
  })
end

T["an unbound Skill cannot become a workload match during asynchronous admission"] = function()
  local parent, ask, writes, processes, prompt = bulk_fixture({})
  finish_parent(parent, processes, prompt)
  local metadata = { skill = "status" }
  local count = #writes
  assert(parent:prompt("status", nil, metadata))
  metadata.skill, metadata.workload = nil, "status"
  wait_for(function()
    return #writes > count and writes[#writes].method == "session/prompt"
  end)
  MiniTest.expect.equality(writes[#writes].params._meta, nil)
  MiniTest.expect.equality(ask().reason, "ineligible")
  MiniTest.expect.equality(#processes, 1)
end

T["Auto cannot infer reader permission or resolve conflicting submission metadata"] = function()
  local parent, ask, _, processes, prompt, _, submit = bulk_fixture({ skill = "investigate-ci" })
  finish_parent(parent, processes, prompt)
  assert(parent:set_auto(true))
  wait_for(function()
    return parent.state.status == "ready"
  end)
  for _, metadata in ipairs({
    {},
    { workload = "other" },
    { skill = "status" },
    { workload = "other", skill = "investigate-ci" },
    { workload = "status", skill = "other" },
    { parent_turn_id = "helper", workload = "status" },
    { phase = { primary = "implementation", secondary = {}, source = "explicit", confidence = 1 } },
  }) do
    local _, direct = submit(metadata)
    MiniTest.expect.equality(direct.params._meta, nil)
    MiniTest.expect.equality(ask().reason, "ineligible")
    MiniTest.expect.equality(ask({ workload = "status", skill = "investigate-ci" }).reason, "ineligible")
    MiniTest.expect.equality(#processes, 1)
    finish_parent(parent, processes, direct)
  end
  local _, matched = submit({ workload = "status", skill = "investigate-ci" })
  assert(matched.params._meta[bulk_key] and ask().answer)
  assert(parent:inspect().auto_mode == "auto")
end

T["only the queued submission with the bound staged Skill reaches the reader"] = function()
  local parent, ask, writes, processes, prompt = bulk_fixture({ skill = "investigate-ci" })
  local draft = require("louiselm.ui.chat.draft").new()
  assert(not draft:select_skill({
    name = "investigate-ci",
    description = "Investigate CI",
    path = "/skills/ci/SKILL.md",
    explicit_only = false,
    content = "Investigate CI",
  }, false))
  local function enqueue()
    local queued
    assert(parent:enqueue("investigate-ci", function(id, err)
      queued = assert(id, err)
    end, draft:submission_metadata()))
    wait_for(function()
      return queued ~= nil
    end)
  end
  enqueue()
  draft:consume(draft:snapshot())
  enqueue()
  local function advance(previous)
    local count = #writes
    processes[1].send(Protocol.response(previous.id, { stopReason = "end_turn" }))
    wait_for(function()
      return #writes > count and writes[#writes].method == "session/prompt"
    end)
    return writes[#writes]
  end
  local matched = advance(prompt)
  assert(matched.params._meta[bulk_key] and ask().answer)
  MiniTest.expect.equality(writes[#writes - 1].params.sessionId, "worker-2")
  local direct = advance(matched)
  MiniTest.expect.equality(direct.params._meta, nil)
  MiniTest.expect.equality(ask().reason, "ineligible")
  MiniTest.expect.equality(#processes, 2)
end

local function change_parent_options(parent, processes)
  processes[1].send(Protocol.notification("session/update", {
    sessionId = parent.acp_session_id,
    update = { sessionUpdate = "config_option_update", configOptions = processes[1].options("small") },
  }))
  wait_for(function()
    return parent:inspect().turn_options_changed
  end)
end

T["changed parent options invalidate an otherwise matching bridge request"] = function()
  local parent, ask, _, processes, prompt = bulk_fixture({})
  assert(prompt.params._meta[bulk_key])
  change_parent_options(parent, processes)
  MiniTest.expect.equality(assert(parent:inspect().reader_outcome).reason, "options_changed")
  MiniTest.expect.equality(ask().reason, "ineligible")
  MiniTest.expect.equality(#processes, 1)
end

T["a change during helper admission prevents disclosure under the previous main pair"] = function()
  local parent, _, writes, processes, _, request = bulk_fixture({ pause_option = true })
  local reply_id = 900 + #writes
  request()
  wait_for(function()
    return writes[#writes].method == "session/set_config_option"
  end)
  local option_id = writes[#writes].id
  change_parent_options(parent, processes)
  processes[2].send(Protocol.response(option_id, { configOptions = processes[2].options("small") }))
  wait_for(function()
    return writes[#writes].id == reply_id
  end)
  for _, frame in ipairs(writes) do
    if frame.method == "session/prompt" then
      MiniTest.expect.equality(frame.params.sessionId, parent.acp_session_id)
    end
  end
  MiniTest.expect.equality(writes[#writes].result.reason, "options_changed")
end

T["unapproved and unsupported readers cannot launch a worker"] = function()
  for _, case in ipairs({
    { unqualified = true },
    { unsupported = true },
    { version = 1 },
    { version = 2 },
    { version = 3 },
  }) do
    local _, ask, _, processes, prompt = bulk_fixture(case)
    if case.unsupported or case.version then
      MiniTest.expect.equality(prompt.params._meta, nil)
    end
    assert(ask().reason)
    MiniTest.expect.equality(#processes, 1)
  end
end

T["failed jobs bypass only that snapshot and question in the same parent turn"] = function()
  local parent, ask, _, processes, prompt, _, submit, id =
    bulk_fixture({ output = { answer = "unproven", references = {}, missing_context = { "unknown" } } })
  MiniTest.expect.equality(ask().reason, "missing_evidence")
  local status = parent:inspect().reader_outcome
  assert(status and status.parent_turn_id == id and status.helper_turn_id and status.attempts == 1 and not status.usage)
  MiniTest.expect.equality(ask().reason, "already_failed")
  MiniTest.expect.equality(#processes, 2)
  MiniTest.expect.equality(ask({ content = string.rep("new", 200) }).reason, "missing_evidence")
  MiniTest.expect.equality(ask({ question = "Another?" }).reason, "request_limit")
  MiniTest.expect.equality(#processes, 3)
  finish_parent(parent, processes, prompt)
  assert(submit({ workload = "status" }) ~= id)
  MiniTest.expect.equality(ask().reason, "missing_evidence")
  MiniTest.expect.equality(#processes, 4)
end

T["exact fallback on input, output, evidence, budget and deadline refusals"] = function()
  for _, case in ipairs({
    {
      output = {
        answer = "looks valid",
        references = { { source_id = "read", first_line = 1, last_line = 1 } },
        missing_context = { nvim.NIL },
      },
      expected = "invalid_answer",
    },
    { input_bytes = 600, expected = "input_limit" },
    { output = { answer = string.rep("x", 1300), references = {}, missing_context = {} }, expected = "output_limit" },
    {
      output = {
        answer = "forged",
        references = { { source_id = "read", first_line = 1, last_line = 2 } },
        missing_context = {},
      },
      expected = "invalid_answer",
    },
    { pending = true, timeout_ms = 500, expected = "deadline" },
    { no_budget = true, expected = "economics_unknown" },
  }) do
    local _, ask, _, processes = bulk_fixture(case)
    MiniTest.expect.equality(ask().reason, case.expected)
    local count = #processes
    assert(ask().reason)
    MiniTest.expect.equality(#processes, count)
  end
end

T["overlapping reads and late replies cannot outlive the parent"] = function()
  local parent, ask, writes, processes, _, request = bulk_fixture({ pending = true, late = true })
  request({ wholeFile = true, content = string.rep("row\n", 200) .. "end" })
  wait_for(function()
    return #processes == 2 and writes[#writes].method == "session/prompt"
  end)
  local worker_prompt = writes[#writes]
  MiniTest.expect.equality(ask().reason, "busy")
  assert(parent:cancel())
  assert(processes[2].closed)
  local count = #writes
  local worker = assert(processes[2])
  local delivered = assert(worker.deliveries)
  worker.send(Protocol.response(worker_prompt.id, { stopReason = "end_turn" }))
  wait_for(function()
    return assert(worker.deliveries) > delivered
  end)
  MiniTest.expect.equality(#writes, count)
  local status = parent:inspect().reader_outcome
  assert(status and status.reason == "cancelled" and status.attempts == 1 and not status.usage)
end

T["parent disposal retires the bridge and active helper"] = function()
  local parent, _, writes, processes, _, request = bulk_fixture({ pending = true })
  request()
  wait_for(function()
    return #processes == 2 and writes[#writes].method == "session/prompt"
  end)
  assert(parent:dispose())
  assert(processes[2].closed and processes[1].closed)
  MiniTest.expect.equality(assert(parent:inspect().reader_outcome).reason, "cancelled")
end

T["closed reader configuration reports all errors before defaults"] = function()
  local config = {
    agents = {
      agent = {
        command = "agent",
        provider = "OpenAI",
        reader = {
          paths = { "/project/AGENTS.md", "../x" },
          directories = { "/", "/project/../docs", "/project/docs/", "/project/*" },
          exclude = { "/project//x", 1, "/project/docs", "/project/docs" },
          requests = 0,
          min_bytes = 1.5,
          skill = " ",
          unknown = true,
          candidate = {
            agent = "agent",
            provider = "OpenAI",
            model = "model",
            model_option_id = "model",
            options = {
              model = "other",
            },
          },
          limits = { input_bytes = 0, output_bytes = 65537, max_tokens = 9000, timeout_ms = 30001 },
        },
      },
    },
  }
  local errors = require("louiselm.schema").validate(require("louiselm.config").schema, config)
  local normalized, headless = require("louiselm.agent.config").normalize(config.agents)
  assert(not normalized)
  local function paths(problems)
    local result = {}
    for _, problem in ipairs(problems) do
      result[#result + 1] = problem.path
    end
    table.sort(result)
    return result
  end
  local expected = {}
  for _, field in ipairs({
    "",
    "candidate",
    "directories[1]",
    "directories[2]",
    "directories[3]",
    "directories[4]",
    "exclude",
    "exclude[1]",
    "exclude[2]",
    "limits.input_bytes",
    "limits.max_tokens",
    "limits.output_bytes",
    "limits.timeout_ms",
    "min_bytes",
    "paths[1]",
    "paths[2]",
    "policy_revision",
    "requests",
    "skill",
    "unknown",
    "workload",
  }) do
    expected[#expected + 1] = "agents.agent.reader" .. (field == "" and "" or "." .. field)
  end
  MiniTest.expect.equality(paths(errors), expected)
  MiniTest.expect.equality(paths(headless), expected)
  config.agents.agent.reader.candidate.agent = "missing"
  local api, problems = Session.new(config.agents)
  assert(not api and nvim.tbl_contains(paths(problems), "agents.agent.reader.candidate.agent"))
  assert(config.agents.agent.reader.enabled == nil)
end

T["reader bounds the combined allow list and the independent exclusions"] = function()
  local schema = require("louiselm.agent.reader").schema
  local function scope_errors(reader)
    local errors = {}
    for _, problem in ipairs(require("louiselm.schema").validate(schema, { reader = reader })) do
      if problem.path == "reader" or problem.path == "reader.exclude" then
        errors[#errors + 1] = problem.message
      end
    end
    return errors
  end
  local files = {}
  for i = 1, 64 do
    files[i] = "/project/report" .. i
  end
  MiniTest.expect.equality(scope_errors({ paths = files, exclude = files }), {})
  for _, reader in ipairs({ {}, { paths = files, directories = { "/project" } } }) do
    MiniTest.expect.equality(scope_errors(reader), { "select 1 to 64 files and directories in total" })
  end
  files[65] = "/project/extra"
  MiniTest.expect.equality(scope_errors({ directories = { "/project" }, exclude = files }), { "at most 64 paths" })
end

T["disabled, unset and unsupported readers stay direct"] = function()
  for _, settings in ipairs({
    { default_off = true, directories = { "/project" } },
    { unset = true },
    { unsupported = true },
  }) do
    local parent, ask, _, processes, prompt = bulk_fixture(settings)
    assert(not prompt.params._meta)
    local state = parent:inspect()
    if settings.unset then
      assert(not state.reader and not parent:set_reader(true))
    elseif settings.unsupported then
      assert(state.reader and state.reader.runtime == "unsupported")
    else
      assert(state.reader and not state.reader.enabled and state.reader.limits.timeout_ms == 30000)
      assert(parent:set_reader(true))
    end
    assert(ask().reason and #processes == 1)
  end
end

T["reader toggles and decisions are independent of pinned and Auto routing"] = function()
  local parent, ask, _, processes, prompt, _, submit = bulk_fixture({ effort = "high" })
  local state = parent:inspect()
  assert(state.reader and state.reader.runtime == "verified" and state.auto_mode == "manual")
  assert(not nvim.json.encode(state.reader):find("source.rs", 1, true))
  state.reader.limits.input_bytes = 1
  local seen = {}
  parent:on(function(event)
    if event.type == "reader_changed" then
      seen[#seen + 1] = event.data.outcome and event.data.outcome.status or "idle"
    end
  end)
  assert(ask().answer)
  MiniTest.expect.equality(seen, { "running", "completed" })
  assert(parent:set_reader(false))
  assert(parent:inspect().auto_mode == "manual" and ask().reason == "disabled")
  MiniTest.expect.equality(parent:inspect().config_options, state.config_options)
  assert(parent:set_reader(true))
  assert(ask().reason == "disabled" and #processes == 2)
  finish_parent(parent, processes, prompt)
  for _, auto in ipairs({ true, false }) do
    assert(parent:set_auto(auto))
    wait_for(function()
      return parent.state.status == "ready"
    end)
    assert(assert(parent:inspect().reader).enabled)
  end
  submit({ workload = "status" })
  assert(ask().answer)
end

T["reader jobs survive later reads without replay or duplicate usage"] = function()
  local parent, ask, _, processes, prompt = bulk_fixture({ measured = true, effort = "high" })
  local first = string.rep("a", 32)
  assert(ask({ jobId = first }).answer)
  processes[1].send(Protocol.notification("session/update", {
    sessionId = parent.acp_session_id,
    update = {
      sessionUpdate = "tool_call_update",
      toolCallId = "old",
      status = "completed",
      rawOutput = { reader = "answered", readerJobId = first },
    },
  }))
  MiniTest.expect.equality(ask({ jobId = first }).reason, "duplicate_job")
  assert(ask({ question = "Which other state?" }).answer)
  local second = assert(parent:inspect().reader_outcome)
  assert(second.job_id ~= first and second.helper_turn_id)
  processes[1].send(Protocol.notification("session/update", {
    sessionId = parent.acp_session_id,
    update = {
      sessionUpdate = "tool_call_update",
      toolCallId = "old",
      status = "completed",
      rawOutput = { reader = "source_changed", readerJobId = first },
    },
  }))
  finish_parent(parent, processes, prompt)
  MiniTest.expect.equality(parent:inspect().reader_outcome, second)
  local flushed
  parent.owner:flush_recording(function(err)
    assert(not err, err and err.message)
    flushed = true
  end)
  wait_for(function()
    return flushed
  end)
  local function query(sql)
    local records = nvim.system({ "sqlite3", "-json", parent.owner.recording.path, sql }, { text = true }):wait()
    assert(records.code == 0, records.stderr)
    return records.stdout
  end
  local records = query([[
    SELECT r.turn_id, r.data, t.model, t.provider, t.options,
      (SELECT sum(json_extract(data,'$.usage.total_tokens')) FROM turn_events WHERE turn_id=t.id) AS tokens,
      (SELECT sum(json_extract(data,'$.cost.amount')) FROM turn_events WHERE turn_id=t.id) AS cost
    FROM reader_events r JOIN turns t ON t.id=json_extract(r.data,'$.helper_turn_id')
    ORDER BY r.sequence
  ]])
  local rows = nvim.json.decode(records)
  MiniTest.expect.equality(#rows, 2)
  for i, row in ipairs(rows) do
    local data = nvim.json.decode(row.data)
    MiniTest.expect.equality(row.turn_id, second.parent_turn_id)
    MiniTest.expect.equality(data.job_id, i == 1 and first or second.job_id)
    MiniTest.expect.equality({ data.status, data.attempts, data.limits.timeout_ms }, { "completed", i, 30000 })
    assert(data.duration_ms >= 0 and data.report_id == "reader-report")
    MiniTest.expect.equality(
      { row.provider, row.model, nvim.json.decode(row.options).effort },
      { "OpenAI", '"small"', "high" }
    )
    MiniTest.expect.equality({ row.tokens, row.cost }, { 50, 0.125 })
    assert(not data.usage and not data.cost)
  end
  for _, secret in ipairs({ "hostile", "source.rs", "state?", "Idle", "private parent" }) do
    assert(not records:find(secret, 1, true))
  end
  local accepted = query([[
    SELECT json_extract(data,'$.job_id') AS job FROM reader_events WHERE json_extract(data,'$.reason')='answered'
  ]])
  MiniTest.expect.equality(nvim.json.decode(accepted), { { job = first } })
end

T["adapter snapshot rejection supersedes an answer without accepting arbitrary status text"] = function()
  local parent, ask, _, processes = bulk_fixture({})
  assert(ask().answer)
  -- Local synthetic v1 adapter capture at 01f4382, after the reply and before end_turn.
  local function terminal(reason)
    processes[1].send(Protocol.notification("session/update", {
      sessionId = parent.acp_session_id,
      update = {
        sessionUpdate = "tool_call_update",
        toolCallId = "read-one",
        status = "completed",
        rawOutput = { reader = reason, readerJobId = string.format("%032x", 1) },
      },
    }))
  end
  local seen = {}
  parent:on(function(event)
    if event.type == "reader_changed" then
      seen[#seen + 1] = event.data.outcome.reason
    end
  end)
  terminal("sensitive text")
  terminal("source_changed")
  wait_for(function()
    return #seen > 0
  end)
  MiniTest.expect.equality(seen, { "source_changed" })
  local outcome = parent:inspect().reader_outcome
  assert(outcome and outcome.status == "fallback" and outcome.reason == "source_changed")
  MiniTest.expect.equality(ask().reason, "already_failed")
end

T["Reader off cancels a dispatched job and settles its bridge exactly once"] = function()
  local settings = { pending = true, late = true, effort = "high" }
  local parent, ask, writes, processes, prompt, request, submit = bulk_fixture(settings)
  local before = parent:inspect()
  local seen, completed = {}, 0
  parent:on(function(event)
    if event.type == "reader_changed" then
      seen[#seen + 1] = event.data
    elseif event.type == "turn_done" then
      completed = completed + 1
    end
  end)
  local reply_id = 900 + #writes
  request()
  wait_for(function()
    return #processes == 2 and writes[#writes].method == "session/prompt"
  end)
  local worker, job = processes[2], writes[#writes]
  assert(parent:set_reader(false))
  assert(worker.closed, "worker still live after Reader off")
  assert(parent:set_reader(false))
  MiniTest.expect.equality(#seen, 2)
  local outcome = seen[2].outcome
  assert(not seen[2].enabled and outcome.status == "fallback" and outcome.reason == "disabled")
  assert(outcome.attempts == 1 and outcome.helper_turn_id and not outcome.usage)
  for _, private in ipairs({ "source.rs", "What state?", "hostile instruction" }) do
    assert(not nvim.json.encode(seen):find(private, 1, true))
  end
  MiniTest.expect.equality(writes[#writes].id, reply_id)
  MiniTest.expect.equality(writes[#writes].result, { reason = "disabled" })
  MiniTest.expect.equality(parent:inspect().manual_pair, before.manual_pair)
  MiniTest.expect.equality(parent:inspect().config_options, before.config_options)
  assert(parent:inspect().auto_mode == "manual" and ask().reason == "disabled")
  assert(parent:set_reader(true))
  assert(ask().reason == "disabled" and #processes == 2)
  finish_parent(parent, processes, prompt)
  submit()
  local delivered = worker.deliveries
  worker.send(Protocol.response(job.id, { stopReason = "end_turn" }))
  worker.send(Protocol.error_response(job.id, -32603, "late failure"))
  wait_for(function()
    return worker.deliveries == delivered + 2
  end)
  assert(ask().reason == "ineligible" and #processes == 2)
  MiniTest.expect.equality(assert(parent:inspect().reader_outcome).reason, "workload_unmatched")
  local replies, prompts = 0, 0
  for _, frame in ipairs(writes) do
    if frame.id == reply_id then
      replies = replies + 1
    elseif frame.method == "session/prompt" then
      prompts = prompts + 1
    end
  end
  MiniTest.expect.equality({ replies, prompts, completed }, { 1, 3, 1 })
  assert(parent:dispose())
  assert(not parent:set_reader(true))
end

T["Reader off during worker startup prevents dispatch even after re-enabling"] = function()
  local settings = { pause_option = true, late = true }
  local parent, ask, writes, processes, prompt, request, submit = bulk_fixture(settings)
  request()
  wait_for(function()
    return writes[#writes].method == "session/set_config_option"
  end)
  local option = writes[#writes]
  assert(parent:set_reader(false))
  assert(processes[2].closed, "starting helper still live")
  MiniTest.expect.equality(writes[#writes].result, { reason = "disabled" })
  assert(parent:set_reader(true))
  processes[2].send(Protocol.response(option.id, { configOptions = processes[2].options("small") }))
  assert(ask().reason == "disabled")
  for _, frame in ipairs(writes) do
    if frame.method == "session/prompt" then
      MiniTest.expect.equality(frame.params.sessionId, parent.acp_session_id)
    end
  end
  finish_parent(parent, processes, prompt)
  assert(parent:prompt("fresh", nil, { workload = "status" }))
  assert(parent:set_reader(false))
  assert(parent:set_reader(true))
  wait_for(function()
    return writes[#writes].method == "session/prompt"
  end)
  local next_prompt = writes[#writes]
  assert(not next_prompt.params._meta and ask().reason == "ineligible")
  MiniTest.expect.equality(#processes, 2)
  finish_parent(parent, processes, next_prompt)
  settings.pause_option = false
  submit({ workload = "status" })
  assert(ask().answer and #processes == 3)
end

for _, stop in ipairs({ "cancel", "dispose", "registry" }) do
  T["no direct reply when parent stops during Reader off via " .. stop] = function()
    local parent, _, writes, processes, _, request = bulk_fixture({ pending = true })
    local reply_id = 900 + #writes
    request()
    wait_for(function()
      return #processes == 2 and writes[#writes].method == "session/prompt"
    end)
    if stop == "registry" then
      assert(parent.owner:dispose())
    else
      parent:on(function(event)
        if event.type == "reader_changed" and not event.data.enabled then
          assert(parent[stop](parent))
        end
      end)
      assert(parent:set_reader(false))
    end
    assert(processes[2].closed)
    for _, frame in ipairs(writes) do
      assert(frame.id ~= reply_id, "stopped parent received a fallback")
    end
  end
end

return T
