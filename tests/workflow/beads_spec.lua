local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()
local DIGEST = "sha256:" .. string.rep("a", 64)

local function now_ms()
  local seconds, microseconds = nvim.uv.gettimeofday()
  return seconds * 1000 + math.floor(microseconds / 1000)
end

local function later(callback, first, second)
  local timer = assert(nvim.uv.new_timer())
  timer:start(0, 0, function()
    timer:close()
    callback(first, second)
  end)
end

---@param clock? fun(): integer
local function fixture(clock)
  local f = { calls = {}, prepared = {}, workers = {}, verifiers = {}, handoffs = {}, finished = 0 }
  f.options = {
    now_ms = clock,
    agent_id = "codex",
    envelope = {
      run_id = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
      envelope_id = "env",
      envelope_revision = 1,
      expires_at_ms = 9999999999999,
      verification_plan_digest = DIGEST,
      max_sessions = 4,
      bead_scope = { issue_ids = { "b-1", "b-2" }, max_mutations = 2 },
    },
    bead_ids = { "b-1", "b-2" },
    prepare = function(id, done, expected_head)
      MiniTest.expect.equality(nvim.in_fast_event(), false)
      f.prepared[#f.prepared + 1] = id
      if expected_head then
        f.prepared_heads = f.prepared_heads or {}
        f.prepared_heads[#f.prepared_heads + 1] = expected_head
      end
      local index = #f.prepared
      local grant = {
        request = {
          schema = "louiselm.launch.request/3",
          protocol_version = 1,
          request_id = "request-" .. index,
          authorization_id = "authorization-" .. index,
          session_id = "worker-" .. index,
          run_id = f.options.envelope.run_id,
          envelope_id = "env",
          envelope_revision = 1,
          agent_id = "codex",
          skills = { mode = "enabled", generation_digest = DIGEST, view_digest = "sha256:" .. string.rep("c", 64) },
          session_input_manifest_id = DIGEST,
        },
        beads_mutations = { issue_ids = { id }, role = "worker" },
      }
      f.prepared_grant = grant
      local verifier_grant = {
        request = nvim.tbl_extend("force", {}, grant.request, {
          request_id = "verify-request-" .. index,
          authorization_id = "verify-authorization-" .. index,
          session_id = "verifier-" .. index,
        }),
      }
      f.verifier_grant = verifier_grant
      f.prepare_done = function()
        later(done, {
          grant = grant,
          prompt = "Work on " .. id,
          base_commit = f.snapshot_wrong and string.rep("f", 40) or expected_head,
          verification = {
            snapshot = "/fixture/snapshot",
            snapshot_digest = DIGEST,
            plan = "/fixture/plan",
            plan_digest = DIGEST,
            verifier_grant = verifier_grant,
          },
        })
      end
      if not f.hold_prepare then
        f.prepare_done()
      end
      return true
    end,
    on_worker = function(result, done)
      MiniTest.expect.equality(nvim.in_fast_event(), false)
      f.handoffs[#f.handoffs + 1] = result
      f.verify_done = done
    end,
    system = function(argv, options, done)
      f.calls[#f.calls + 1] = argv
      local response
      if argv[2] == "verification" then
        local input = nvim.json.decode(options.stdin)
        if input.kind == "export" or input.kind == "run" then
          f[input.kind .. "_requests"] = f[input.kind .. "_requests"] or {}
          table.insert(f[input.kind .. "_requests"], input.request)
          -- Native broker/supervisor verification accepts at most 61 minutes,
          -- not the whole 180-minute expiry from live Run fddd29b9 (1uqo1).
          local remaining = input.request.expires_at_ms - (clock or now_ms)()
          if remaining <= 0 or remaining > 3660000 then
            f.deadline_refusal = "expired"
            later(done, { code = 2, stdout = "", stderr = "" })
            return { kill = function() end }
          end
        end
        if input.kind == "stage" then
          f.stage_requests = f.stage_requests or {}
          f.stage_requests[#f.stage_requests + 1] = input
          response = { kind = "staged", input_digest = DIGEST }
        elseif input.kind == "park" then
          response = { kind = "parked", head = { sequence = 2, digest = DIGEST } }
        elseif input.kind == "export" then
          response = {
            kind = "exported",
            export_digest = DIGEST,
            evidence = {
              job = { job_digest = DIGEST, command_count = 1 },
            },
          }
        elseif input.kind == "run" then
          f.run_calls = (f.run_calls or 0) + 1
          f.last_run = input.request
          response = { kind = "executed", commands_passed = true }
        elseif input.kind == "status" then
          response = f.unknown_verification
              and { kind = "status", commands_passed = false, status = { state = "unknown" } }
            or {
              kind = "status",
              commands_passed = not f.fail_verification,
              status = {
                state = "completed",
                detail = {
                  execution = {
                    request = { request_id = "verify-observation-" .. #f.verifiers },
                    steps = { { state = "completed", exit_code = f.fail_verification and 7 or 0, timed_out = false } },
                  },
                },
              },
            }
        end
        if input.kind == "run" and f.unknown_verification then
          later(done, { code = 1, stdout = "", stderr = "" })
          return { kill = function() end }
        end
        if input.kind == "export" and f.hold_export then
          f.export_done = function()
            later(done, { code = 0, stdout = nvim.json.encode(response), stderr = "" })
          end
          return { kill = function() end }
        end
      elseif argv[2] == "session" then
        response = {
          state = "running",
          broker_head = {
            sequence = argv[4]:match("^verifier") and 1 or 1,
            digest = DIGEST,
          },
        }
      elseif argv[2] == "promotion" then
        local input = nvim.json.decode(options.stdin)
        if argv[3] == "save" then
          f.saved_selection = nvim.deepcopy(input.selection)
          f.save_calls = (f.save_calls or 0) + 1
          MiniTest.expect.equality(f.workers[#f.workers].disposed, 0)
          if f.fail_save then
            later(done, { code = 1, stdout = "", stderr = "" })
            return { kill = function() end }
          end
          response = { schema = "louiselm.run-saved-result/1", result_id = input.selection.request_id }
        elseif argv[3] == "preview" then
          f.preview_calls = (f.preview_calls or 0) + 1
          MiniTest.expect.equality(input.result_id, f.saved_selection.request_id)
          local selection = nvim.deepcopy(f.saved_selection)
          if f.preview_with_deadline then
            selection.expires_at_ms = 1
          end
          response = {
            schema = "louiselm.run-promotion-preview/1",
            selection = selection,
            changes = { added = { "file" }, modified = {}, deleted = {} },
            approval_digest = DIGEST,
          }
        elseif argv[3] == "discard" then
          f.discard_calls = (f.discard_calls or 0) + 1
          response = { kind = "saved_result", result = { discarded = true } }
        else
          f.commit_calls = (f.commit_calls or 0) + 1
          if f.fail_promotion_commit then
            later(done, { code = 1, stdout = "", stderr = f.promotion_stderr or "private unstructured diagnostic" })
            return { kill = function() end }
          end
          response = {
            schema = "louiselm.run-promotion-commit/1",
            bead_id = f.saved_selection.bead_id,
            commit = string.rep("b", 40),
          }
        end
      elseif argv[2] == "run" then
        local input = nvim.json.decode(options.stdin)
        if input.kind == f.refuse and (input.kind ~= "session" or #f.workers > 0) then
          f.refusals = (f.refusals or 0) + 1
          later(done, f.refusal)
          return { kill = function() end }
        end
        if input.kind == "provider_status" then
          response = f.provider_status
            or {
              kind = "provider_status",
              run_id = f.options.envelope.run_id,
              envelope_digest = DIGEST,
              hold = f.provider_hold or nvim.NIL,
            }
          later(done, { code = 0, stdout = nvim.json.encode(response), stderr = "" })
          return { kill = function() end }
        end
        if input.kind == "session" and f.child_hold then
          response = { kind = "held", envelope_digest = DIGEST, hold = f.child_hold }
          later(done, { code = 0, stdout = nvim.json.encode(response), stderr = "" })
          return { kill = function() end }
        end
        if input.kind == "bead_failure" then
          MiniTest.expect.equality(input.run_id, nil)
          f.failure_requests = f.failure_requests or {}
          f.failure_requests[#f.failure_requests + 1] = input.report
          response = {
            kind = "bead_failure",
            receipt = {
              request_id = input.report.request_id,
              operation_id = "11111111-2222-4333-8444-555555555555",
              outcome = { kind = f.unknown_comment and "unknown" or "completed" },
            },
          }
          later(done, { code = 0, stdout = nvim.json.encode(response), stderr = "" })
          return { kill = function() end }
        end
        local request = input.grant and input.grant.request
        response = {
          kind = input.kind,
          receipt = {
            schema = input.kind == "run" and "louiselm.broker.run-authorization/1"
              or "louiselm.broker.child-authorization/1",
            run_id = f.options.envelope.run_id,
            envelope_revision = 1,
            envelope_digest = DIGEST,
            session_id = request and request.session_id,
            authorization_id = request and request.authorization_id,
            request_digest = request
              and "sha256:" .. nvim.fn.sha256(assert(require("louiselm.acp.launch").encode(request))),
          },
        }
        if f.wrong_digest and request then
          response.receipt.request_digest = DIGEST
        end
      elseif argv[2] == "--require-interface=1" and argv[3] == "phone-control" then
        response = {
          v = 1,
          type = "prepared_admitted",
          run_id = f.wrong_prepared_run and "different" or f.options.envelope.run_id,
          registration_id = f.options.prepared.registration_id,
          revision = f.options.prepared.revision,
          token = "private-ledger-token",
        }
      else
        response = { token = "private-ledger-token" }
      end
      later(done, { code = 0, stdout = nvim.json.encode(response), stderr = "" })
      return { kill = function() end }
    end,
    session_api = {
      create_session = function(_, name, options, ready)
        MiniTest.expect.equality(nvim.in_fast_event(), false)
        if f.create_error then
          return nil, f.create_error
        end
        local worker = { status = "starting", options = options, agent = name, cancelled = 0, disposed = 0 }
        function worker:inspect()
          return {
            status = self.status,
            agent = name,
            acp_session_id = "acp-" .. #f.workers,
            working_dir = options.cwd,
            session_failure = self.session_failure,
          }
        end
        function worker:cancel()
          self.cancelled = self.cancelled + 1
          return true
        end
        function worker:dispose()
          self.disposed = self.disposed + 1
          self.status = "disposed"
          return true
        end
        function worker:prompt(prompt, done)
          self.status = "running"
          self.prompt_text = prompt
          self.complete = function(err)
            self.status = "ready"
            later(done, { stopReason = "end_turn" }, err)
          end
          return "turn-" .. #f.workers
        end
        if options.permission_policy.name == "contained-verifier" then
          f.verifiers[#f.verifiers + 1] = worker
        else
          f.workers[#f.workers + 1] = worker
        end
        later(function()
          if f.startup_error then
            worker.status = "error"
            ready(nil, f.startup_error)
            return
          end
          worker.status = "ready"
          ready(worker)
        end)
        return worker
      end,
    },
  }
  function f:start()
    self.runner = assert(require("louiselm.workflow.beads").new(self.options))
    MiniTest.finally(function()
      self.runner:dispose()
    end)
    assert(self.runner:start(function(ok, err, summary)
      self.finished = self.finished + 1
      self.ok, self.error, self.summary = ok, err, summary
    end))
  end
  return f
end

local function wait(predicate)
  MiniTest.expect.equality(nvim.wait(2000, predicate, 1), true)
end

local function operator_view(f)
  f.runner = assert(require("louiselm.workflow.beads").new(f.options))
  MiniTest.finally(function()
    f.runner:dispose()
  end)
  local buffer = assert(require("louiselm.ui.bead_run").open(f.runner))
  MiniTest.finally(function()
    if nvim.api.nvim_buf_is_valid(buffer) then
      nvim.api.nvim_buf_delete(buffer, { force = true })
    end
  end)
  return buffer
end

local function stopped_view(f, buffer)
  wait(function()
    return f.runner.status == "disposed"
  end)
  return nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)
end

for _, case in ipairs({
  { "missing", "louiselm-capture not found. Check Neovim's PATH." },
  { "unexecutable", "cannot execute louiselm-capture. Check execute permissions." },
}) do
  T["Run view identifies the " .. case[1] .. " admission client"] = function()
    local f = fixture()
    local directory = nvim.fn.tempname()
    assert(nvim.fn.mkdir(directory) == 1)
    MiniTest.finally(function()
      nvim.fn.delete(directory, "rf")
    end)
    if case[1] == "unexecutable" then
      local client = directory .. "/louiselm-capture"
      assert(nvim.fn.writefile({}, client) == 0)
      assert(nvim.fn.setfperm(client, "rw-------") == 1)
    end
    local system = f.options.system
    f.options.system = function(argv, options, done)
      if argv[1] == "louiselm-capture" then
        options.env = { PATH = directory }
        options.clear_env = true
        return nvim.system(argv, options, done)
      end
      return system(argv, options, done)
    end
    local buffer = operator_view(f)
    local lines = stopped_view(f, buffer)
    MiniTest.expect.equality(table.concat(lines, "\n"):find(directory, 1, true), nil)
    MiniTest.expect.equality(lines[1], "Run stopped: Run admission failed: " .. case[2])
    MiniTest.expect.equality(f.prepared, {})
    MiniTest.expect.equality(f.workers, {})
  end
end

-- Canonical CLI bytes from InspectError::canonical_bytes (skills-core/src/broker/operator.rs).
local function diagnostic(code, action)
  return string.format('{"schema":"louiselm.operator-error/1","error":"%s","next_action":"%s"}', code, action)
end

for _, case in ipairs({
  { "run", "Run authorization", 2, "invalid_request", "check_request", "Check the request." },
  { "dispatch", "Run dispatch", 3, "broker_unavailable", "check_broker_service", "Check the broker service." },
  {
    "session",
    "child Session authorization",
    4,
    "authentication_refused",
    "use_configured_operator",
    "Use the configured operator.",
  },
  { "provider_status", "Provider status check", 5, "unknown_session", "check_session_id", "Check the Session ID." },
  {
    "bead_failure",
    "Bead failure comment",
    6,
    "status_unavailable",
    "retry_inspection",
    "Inspect broker state again.",
  },
}) do
  local kind, operation, exit = case[1], case[2], case[3]
  local code, action, advice = case[4], case[5], case[6]
  T["Run view identifies failed " .. kind .. " without retry"] = function()
    local f = fixture()
    if kind == "dispatch" then
      f.options.envelope.expires_at_ms = 0
      f.options.draft = {
        schema = "louiselm.broker.run-draft/1",
        envelope = nvim.deepcopy(f.options.envelope),
        execution = { kind = "duration", duration_ms = 1800000 },
      }
    end
    -- Reproduce the observed failed-worker count before a later refusal.
    -- The historical UI did not establish which later operation failed.
    f.refuse = kind
    f.refusal = { code = exit, stderr = diagnostic(code, action), stdout = "private" }
    local buffer = operator_view(f)
    if kind == "provider_status" or kind == "bead_failure" or kind == "session" then
      wait(function()
        return f.workers[1] and f.workers[1].complete
      end)
      f.workers[1].complete("private worker failure")
      if kind ~= "provider_status" then
        wait(function()
          return f.verify_done ~= nil
        end)
        later(f.verify_done, false)
      end
    end
    local lines = stopped_view(f, buffer)
    MiniTest.expect.equality(
      lines[1],
      "Run stopped: Control broker " .. operation .. " failed (" .. code .. "). " .. advice
    )
    MiniTest.expect.equality(table.concat(lines, "\n"):find("private", 1, true), nil)
    MiniTest.expect.equality(f.refusals, 1)
    MiniTest.expect.equality(#f.verifiers, 0)
    if kind == "session" or kind == "bead_failure" then
      MiniTest.expect.equality(lines[2], "Accepted: 0 | Rejected: 0 | Failed: 1")
      MiniTest.expect.equality(
        f.runner.summary.failed[1].comment_status,
        kind == "session" and "confirmed" or "unconfirmed"
      )
    end
    if kind == "run" or kind == "dispatch" then
      MiniTest.expect.equality(#f.workers, 0)
    else
      MiniTest.expect.equality(#f.workers, 1)
      MiniTest.expect.equality(f.workers[1].disposed, 1)
    end
  end
end

T["untrusted broker diagnostics cannot supply operator advice"] = function()
  for _, stderr in ipairs({
    "private",
    diagnostic("private", "check_request"),
    diagnostic("invalid_request", "private"),
    diagnostic("broker_unavailable", "check_broker_service"),
    diagnostic("invalid_request", "check_request") .. string.rep("x", 4096),
  }) do
    local f = fixture()
    f.refuse = "run"
    f.refusal = { code = 2, stderr = stderr, stdout = "private" }
    f:start()
    wait(function()
      return f.finished == 1
    end)
    MiniTest.expect.equality(f.error, "Control broker Run authorization failed. Inspect broker state.")
    MiniTest.expect.equality(f.prepared, {})
  end
end

T["prepared owner admission follows broker authorization before Session attachment"] = function()
  local f = fixture()
  f.options.prepared = { registration_id = string.rep("2", 32), revision = 3, selection_sha256 = string.rep("3", 64) }
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  local broker, admission, attachment
  for index, argv in ipairs(f.calls) do
    if argv[1] == "louiselm-control" and argv[2] == "run" and not broker then
      broker = index
    end
    if argv[3] == "phone-control" and argv[4] == "admit-prepared" then
      admission = index
    end
    if argv[3] == "run" and argv[4] == "attach" then
      attachment = index
    end
  end
  assert(broker and admission and attachment and broker < admission and admission < attachment)
  MiniTest.expect.equality(f.calls[admission][6], f.options.prepared.registration_id)
  MiniTest.expect.equality(f.runner.phone_admitted, true)
  MiniTest.expect.equality(f.runner.current_progress.phase, "working")
end

T["mismatched prepared owner admission never starts a Session"] = function()
  local f = fixture()
  f.options.prepared = { registration_id = string.rep("2", 32), revision = 3, selection_sha256 = string.rep("3", 64) }
  f.wrong_prepared_run = true
  f:start()
  wait(function()
    return f.finished > 0
  end)
  MiniTest.expect.equality(#f.workers, 0)
  MiniTest.expect.equality(f.ok, false)
  MiniTest.expect.no_equality(f.runner.phone_admitted, true)
  assert(f.error)
end

T["publication precedes finished worker disposal and promotion review"] = function()
  local f = fixture()
  f.options.worktree = { path = "/run-worktree", journal_parent = "/journal", head = string.rep("a", 40) }
  f.options.on_promotion = function(_, decide)
    MiniTest.expect.equality(f.save_calls, 1)
    MiniTest.expect.equality(f.workers[1].disposed, 1)
    MiniTest.expect.equality(f.verifiers[1].disposed, 1)
    f.decide = decide
  end
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  f.workers[1].complete()
  wait(function()
    return f.verify_done ~= nil
  end)
  f.verify_done(true)
  wait(function()
    return f.decide ~= nil
  end)
  MiniTest.expect.equality(f.save_calls, 1)
end

T["late acceptance commits only saved work and never dispatches an expired Run successor"] = function()
  local f = fixture()
  f.options.worktree = { path = "/run-worktree", journal_parent = "/journal", head = string.rep("a", 40) }
  f.options.on_promotion = function(preview, decide)
    MiniTest.expect.equality(preview.selection.expires_at_ms, nil)
    f.decide = decide
  end
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  f.workers[1].complete()
  wait(function()
    return f.verify_done ~= nil
  end)
  f.verify_done(true)
  wait(function()
    return f.decide ~= nil
  end)
  f.runner.options.envelope.expires_at_ms = now_ms() - 1
  later(f.decide, true)
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.ok, true)
  MiniTest.expect.equality(f.summary.accepted, { "b-1" })
  MiniTest.expect.equality(f.summary.continuation_required, true)
  MiniTest.expect.equality(f.commit_calls, 1)
  MiniTest.expect.equality(f.prepared, { "b-1" })
  MiniTest.expect.equality(#f.workers, 1)
end

T["failed result publication preserves producer and stops before review"] = function()
  local f = fixture()
  f.fail_save = true
  f.options.worktree = { path = "/run-worktree", journal_parent = "/journal", head = string.rep("a", 40) }
  f.options.on_promotion = function()
    error("unpublished result cannot open review")
  end
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  f.workers[1].complete()
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.workers[1].disposed, 0)
  MiniTest.expect.equality(f.preview_calls, nil)
  MiniTest.expect.equality(f.ok, false)
end

local function dispatch_fixture(change)
  local f = fixture()
  f.hold_prepare = true
  f.options.envelope.expires_at_ms = 0
  f.options.envelope.commands = nvim.NIL
  f.options.envelope.skill_requests = nvim.NIL
  f.options.envelope.provider_requests = { max_run_requests = 60, expires_at_ms = 0 }
  f.options.draft = {
    schema = "louiselm.broker.run-draft/1",
    envelope = nvim.deepcopy(f.options.envelope),
    execution = { kind = "duration", duration_ms = 1800000 },
  }
  local system = f.options.system
  f.options.system = function(argv, options, done)
    if argv[2] == "run" and options.stdin then
      local input = nvim.json.decode(options.stdin)
      if input.kind == "dispatch" then
        assert(#f.stage_requests == 1 and #f.workers == 0, "check fixed inputs before consuming authority")
        local dispatched = now_ms()
        f.expiry = dispatched + input.draft.execution.duration_ms
        local envelope = nvim.deepcopy(input.draft.envelope)
        -- Rust serializes disabled commands as null and omits disabled skill requests.
        envelope.skill_requests = nil
        envelope.expires_at_ms = f.expiry
        envelope.bead_scope.expires_at_ms = f.expiry
        envelope.provider_requests.expires_at_ms = f.expiry
        if change then
          change(envelope)
        end
        later(done, {
          code = 0,
          stdout = nvim.json.encode({
            kind = "dispatch",
            receipt = {
              schema = "louiselm.broker.run-dispatch/1",
              draft_digest = DIGEST,
              dispatched_at_ms = dispatched,
              envelope = envelope,
              authorization = {
                schema = "louiselm.broker.run-authorization/1",
                run_id = envelope.run_id,
                envelope_revision = 1,
                envelope_digest = DIGEST,
              },
            },
          }),
        })
        return { kill = function() end }
      end
    end
    return system(argv, options, done)
  end
  return f
end

T["verification staging reports only canonical ENOSPC before dispatch"] = function()
  for _, suffix in ipairs({ "", "private" }) do
    local f = fixture()
    f.hold_prepare = true
    f.options.envelope.expires_at_ms = 0
    f.options.draft = {
      schema = "louiselm.broker.run-draft/1",
      envelope = nvim.deepcopy(f.options.envelope),
      execution = { kind = "duration", duration_ms = 1800000 },
    }
    f.options.system = function(argv, _, done)
      MiniTest.expect.equality(argv[2], "verification")
      later(done, { code = 7, stderr = diagnostic("staging_enospc", "check_input_space") .. suffix })
      return { kill = function() end }
    end
    f:start()
    f.prepare_done()
    wait(function()
      return f.finished == 1
    end)
    MiniTest.expect.equality(f.workers, {})
    if suffix == "" then
      assert(f.error:find("ENOSPC", 1, true) and f.error:find("verification", 1, true), f.error)
    else
      MiniTest.expect.equality(f.error, "Control broker staged unavailable")
    end
  end
end

T["draft dispatch waits for current inputs and activates one fixed deadline"] = function()
  local f = dispatch_fixture()
  f:start()
  MiniTest.expect.equality(#f.calls, 0)
  MiniTest.expect.equality(#f.workers, 0)
  MiniTest.expect.equality(f.runner:start(function() end), false)
  f.prepare_done()
  wait(function()
    return #f.workers == 1 or f.finished == 1
  end)
  MiniTest.expect.equality(f.error, nil)
  MiniTest.expect.equality(#f.workers, 1)
  MiniTest.expect.equality(f.runner.options.envelope.expires_at_ms, f.expiry)
  MiniTest.expect.equality(#f.prepared, 1)
  MiniTest.expect.equality(#f.stage_requests, 1)
  MiniTest.expect.equality(f.runner.options.draft.envelope.expires_at_ms, 0)
end

T["draft dispatch refuses changed authority before admission"] = function()
  for _, change in ipairs({
    function(e)
      e.skill_requests = { expires_at_ms = e.expires_at_ms }
    end,
    function(e)
      e.provider_requests.max_run_requests = 61
    end,
    function(e)
      e.bead_scope.expires_at_ms = e.expires_at_ms + 1
    end,
    function(e)
      e.envelope_revision = 2
    end,
    function(e)
      e.verification_plan_digest = "sha256:" .. string.rep("b", 64)
    end,
    function(e)
      e.expires_at_ms = e.expires_at_ms + 1
    end,
  }) do
    local f = dispatch_fixture(change)
    f:start()
    f.prepare_done()
    wait(function()
      return f.finished == 1 or #f.workers > 0
    end)
    MiniTest.expect.equality(f.error, "broker returned a mismatched Run authorization")
    MiniTest.expect.equality(#f.workers, 0)
    MiniTest.expect.equality(f.runner.envelope_digest, nil)
  end
end

T["failed draft preparation never authorizes or admits a Run"] = function()
  local f = fixture()
  f.options.envelope.expires_at_ms = 0
  f.options.draft = {
    schema = "louiselm.broker.run-draft/1",
    envelope = nvim.deepcopy(f.options.envelope),
    execution = { kind = "duration", duration_ms = 1800000 },
  }
  f.options.prepare = function(_, done)
    later(done, nil, "source changed; review required")
    return true
  end
  f:start()
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.error, "source changed; review required")
  MiniTest.expect.equality(#f.calls, 0)
  MiniTest.expect.equality(#f.workers, 0)
end

T["worker startup failure stops before another authorization without exposing process prose"] = function()
  local f = fixture()
  f.startup_error = "private startup stderr and credential"
  f.options.on_worker = function(_, continue)
    continue(false)
  end
  f:start()
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.ok, false)
  MiniTest.expect.equality(f.prepared, { "b-1" })
  MiniTest.expect.equality(#f.workers, 1)
  MiniTest.expect.equality(#f.verifiers, 0)
  MiniTest.expect.equality(#(f.failure_requests or {}), 0)
  MiniTest.expect.equality(f.workers[1].prompt_text, nil)
  MiniTest.expect.equality(f.summary.startup_failure, {
    bead_id = "b-1",
    session_id = "worker-1",
    phase = "worker_startup",
    code = "initialization_failed",
    next_step = "inspect",
  })
  MiniTest.expect.equality(f.error:find("worker startup failed", 1, true) ~= nil, true)
  MiniTest.expect.equality(f.summary.text:find("worker_startup/initialization_failed", 1, true) ~= nil, true)
  MiniTest.expect.equality(nvim.inspect(f.summary):find(f.startup_error, 1, true), nil)
  MiniTest.expect.equality(f.error:find(f.startup_error, 1, true), nil)
  assert(f.runner:dispose())
  MiniTest.expect.equality(f.workers[1].disposed, 1)
end

T["worker startup diagnostic survives in the stopped Run handoff"] = function()
  local f = fixture()
  f.startup_error = "LOUISELM_LAUNCH_FAILURE "
    .. nvim.json.encode({
      schema = "louiselm.launch-failure/2",
      run_id = f.options.envelope.run_id,
      session_id = "worker-1",
      phase = "bootstrap_handoff",
      code = "timeout",
      next_step = "inspect",
    })
    .. "\nprivate process prose"
  f:start()
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.ok, false)
  MiniTest.expect.equality(f.prepared, { "b-1" })
  MiniTest.expect.equality(f.summary.startup_failure.phase, "bootstrap_handoff")
  MiniTest.expect.equality(f.summary.startup_failure.code, "timeout")
  MiniTest.expect.equality(f.summary.text:find("bootstrap_handoff/timeout", 1, true) ~= nil, true)
  MiniTest.expect.equality(f.summary.text:find("private process prose", 1, true), nil)
end

T["startup handoff retains the cleanup action without process prose"] = function()
  for _, case in ipairs({
    { "recovery_required", "administrative recovery is required" },
    { "delivery_pending", "terminal cleanup delivery is unconfirmed" },
    { "key_cleanup_pending", "signing-key cleanup needs maintenance" },
  }) do
    local f = fixture()
    f.startup_error = "LOUISELM_LAUNCH_FAILURE "
      .. nvim.json.encode({
        schema = "louiselm.launch-failure/2",
        run_id = f.options.envelope.run_id,
        session_id = "worker-1",
        phase = "workspace_prepare",
        code = "unavailable",
        next_step = case[1],
      })
      .. "\nprivate process prose"
    f:start()
    wait(function()
      return f.finished == 1
    end)
    assert(f.runner:dispose())
    MiniTest.expect.equality(f.finished, 1)
    MiniTest.expect.equality(f.summary.run_id, f.options.envelope.run_id)
    MiniTest.expect.equality(f.workers[1].disposed, 1)
    MiniTest.expect.equality(f.summary.startup_failure, {
      bead_id = "b-1",
      session_id = "worker-1",
      phase = "workspace_prepare",
      code = "unavailable",
      next_step = case[1],
    })
    MiniTest.expect.equality(f.summary.text:find(case[2], 1, true) ~= nil, true)
    MiniTest.expect.equality(f.summary.text:find("private process prose", 1, true), nil)
    MiniTest.expect.equality(f.prepared, { "b-1" })
    MiniTest.expect.equality(#f.workers, 1)
    MiniTest.expect.equality(#f.verifiers, 0)
    MiniTest.expect.equality(#(f.failure_requests or {}), 0)
  end
end

T["immediate worker creation refusal stops without a successor or task failure comment"] = function()
  local f = fixture()
  f.create_error = "private immediate startup failure"
  f:start()
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.ok, false)
  MiniTest.expect.equality(f.prepared, { "b-1" })
  MiniTest.expect.equality(#f.workers, 0)
  MiniTest.expect.equality(#(f.failure_requests or {}), 0)
  MiniTest.expect.equality(f.summary.startup_failure.session_id, "worker-1")
  MiniTest.expect.equality(f.error:find(f.create_error, 1, true), nil)
end

T["payload-free progress follows real worker and verifier boundaries"] = function()
  local f = fixture()
  local events = {}
  f.options.on_progress = function(event)
    MiniTest.expect.equality(nvim.in_fast_event(), false)
    events[#events + 1] = event
  end
  f.options.worktree = { path = "/run-worktree", journal_parent = "/journal", head = string.rep("a", 40) }
  f.options.on_promotion = function(_, decide)
    f.decide = decide
  end
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  MiniTest.expect.equality(events[#events].phase, "working")
  f.workers[1].complete()
  wait(function()
    return f.verify_done ~= nil
  end)
  MiniTest.expect.equality(events[#events].phase, "verifying")
  f.verify_done(true)
  wait(function()
    return f.decide ~= nil
  end)
  MiniTest.expect.equality(events[#events].phase, "awaiting_promotion")
  for _, event in ipairs(events) do
    MiniTest.expect.equality(event.run_id, f.options.envelope.run_id)
    MiniTest.expect.equality(event.index, 1)
    MiniTest.expect.equality(event.total, 2)
    MiniTest.expect.equality(event.bead_id, "b-1")
    for key in pairs(event) do
      assert(nvim.tbl_contains({ "run_id", "bead_id", "index", "total", "phase" }, key))
    end
  end
  f.decide(true)
  wait(function()
    return #f.prepared == 2
  end)
  local phases = {}
  for _, event in ipairs(events) do
    phases[#phases + 1] = event.phase
  end
  assert(nvim.tbl_contains(phases, "promoting"))
  assert(f.runner:dispose())
  local count = #events
  nvim.wait(20, function()
    return false
  end, 1)
  MiniTest.expect.equality(#events, count)
end

T["closing review stops without discard, commit or successor and cancels the UI"] = function()
  local f = fixture()
  f.options.worktree = { path = "/run-worktree", journal_parent = "/journal", head = string.rep("a", 40) }
  local closed = 0
  f.options.on_promotion = function(_, decide)
    f.decide = decide
    return function()
      closed = closed + 1
    end
  end
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  f.workers[1].complete()
  wait(function()
    return f.verify_done ~= nil
  end)
  f.verify_done(true)
  wait(function()
    return f.decide ~= nil
  end)
  later(f.decide, nil, "operator closed promotion review; saved result remains pending")
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.ok, false)
  assert(f.error:find("remains pending", 1, true))
  MiniTest.expect.equality(f.discard_calls, nil)
  MiniTest.expect.equality(f.prepared, { "b-1" })
  MiniTest.expect.equality(f.commit_calls, nil)
  MiniTest.expect.equality(f.summary.failed, {})
  MiniTest.expect.equality(closed, 1)
  f.decide(true)
  assert(f.runner:dispose())
  MiniTest.expect.equality(closed, 1)
end

T["operator view closes real saved review without discarding it"] = function()
  local f = fixture()
  f.options.worktree = { path = "/run-worktree", journal_parent = "/journal", head = string.rep("a", 40) }
  f.options.on_promotion = require("louiselm.ui.run_promotion").prompt
  local buffer = operator_view(f)
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  f.workers[1].complete()
  wait(function()
    return f.verify_done ~= nil
  end)
  f.verify_done(true)
  wait(function()
    return nvim.api.nvim_win_get_config(nvim.api.nvim_get_current_win()).relative == "editor"
  end)
  nvim.api.nvim_feedkeys("q", "mx!", false)
  wait(function()
    return f.runner.status == "disposed"
  end)
  local text = table.concat(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), "\n")
  assert(text:find("Run stopped: operator stopped promotion review", 1, true), text)
  MiniTest.expect.equality(f.discard_calls, nil)
  MiniTest.expect.equality(f.prepared, { "b-1" })
  MiniTest.expect.equality(f.commit_calls, nil)
  MiniTest.expect.equality(f.failure_requests, nil)
  MiniTest.expect.equality(f.runner.summary.accepted, {})
  MiniTest.expect.equality(f.runner.cancel_promotion, nil)
  MiniTest.expect.equality(#nvim.api.nvim_list_wins(), 1)
end

T["disposal closes a pending review and ignores its late acceptance"] = function()
  local f = fixture()
  local closed = 0
  f.options.worktree = { path = "/run-worktree", journal_parent = "/journal", head = string.rep("a", 40) }
  f.options.on_promotion = function(_, decide)
    f.decide = decide
    return function()
      closed = closed + 1
    end
  end
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  f.workers[1].complete()
  wait(function()
    return f.verify_done ~= nil
  end)
  f.verify_done(true)
  wait(function()
    return f.decide ~= nil
  end)
  assert(f.runner:dispose())
  later(f.decide, true)
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(closed, 1)
  MiniTest.expect.equality(f.commit_calls, nil)
  MiniTest.expect.equality(f.prepared, { "b-1" })
end

T["refuses a non-callable clock before starting the Run"] = function()
  local f = fixture()
  f.options.now_ms = false
  local runner, err = require("louiselm.workflow.beads").new(f.options)
  MiniTest.expect.equality(runner, nil)
  MiniTest.expect.equality(err, "now_ms must be a function")
  MiniTest.expect.equality(f.calls, {})
end

local function hold_verification_export(clock)
  local f = fixture(clock)
  local read_ms = clock or now_ms
  f.options.envelope.expires_at_ms = read_ms() + 10800000
  f.hold_export = true
  f:start()
  wait(function()
    return #f.workers == 1 and f.workers[1].complete ~= nil
  end)
  local before_export = read_ms()
  f.workers[1].complete()
  wait(function()
    return f.export_done ~= nil or #f.handoffs == 1
  end)
  MiniTest.expect.equality(f.deadline_refusal, nil)
  MiniTest.expect.equality(#f.export_requests, 1)
  return f, before_export
end

local function finish_verification(f)
  f.export_done()
  wait(function()
    return #f.handoffs == 1
  end)
  MiniTest.expect.equality(f.handoffs[1].verification_passed, true)
  MiniTest.expect.equality(#f.export_requests, 1)
  MiniTest.expect.equality(#f.run_requests, 1)
  return f.run_requests[1].expires_at_ms
end

T["bounds verification operations using the default clock"] = function()
  local f, before_export = hold_verification_export()
  local export_expiry = f.export_requests[1].expires_at_ms
  MiniTest.expect.equality(export_expiry >= before_export + 3600000, true)
  MiniTest.expect.equality(export_expiry <= now_ms() + 3600000, true)
  local before_run = now_ms()
  local run_expiry = finish_verification(f)
  MiniTest.expect.equality(run_expiry >= before_run + 3600000, true)
  MiniTest.expect.equality(run_expiry <= now_ms() + 3600000, true)
end

T["bounds fresh verification operations within a three-hour Run"] = function()
  local now = 1797331706460
  local f = hold_verification_export(function()
    return now
  end)
  local export_expiry = f.export_requests[1].expires_at_ms
  MiniTest.expect.equality(export_expiry, now + 3600000)
  -- Advance only while export is held, so reusing its expiry must fail.
  now = now + 60000
  local run_expiry = finish_verification(f)
  MiniTest.expect.equality(run_expiry, now + 3600000)
  MiniTest.expect.equality(run_expiry > export_expiry, true)
  MiniTest.expect.equality(f.export_requests[1].expires_at_ms, export_expiry)
end

T["verification cannot outlive the remaining Run expiry"] = function()
  local f = fixture()
  f.options.envelope.expires_at_ms = now_ms() + 10000
  f:start()
  wait(function()
    return #f.workers == 1 and f.workers[1].complete ~= nil
  end)
  f.workers[1].complete()
  wait(function()
    return #f.handoffs == 1
  end)
  MiniTest.expect.equality(f.handoffs[1].verification_passed, true)
  MiniTest.expect.equality(f.export_requests[1].expires_at_ms, f.options.envelope.expires_at_ms)
  MiniTest.expect.equality(f.run_requests[1].expires_at_ms, f.options.envelope.expires_at_ms)
end

T["an expired Run cannot authorize verification or a successor"] = function()
  local now = 1797331706460
  local f = fixture(function()
    return now
  end)
  f.options.envelope.expires_at_ms = now + 100
  f:start()
  wait(function()
    return #f.workers == 1 and f.workers[1].complete ~= nil
  end)
  now = f.options.envelope.expires_at_ms
  f.workers[1].complete()
  wait(function()
    return #f.handoffs == 1
  end)
  MiniTest.expect.equality(f.deadline_refusal, "expired")
  MiniTest.expect.equality(f.handoffs[1].verification_passed, false)
  MiniTest.expect.equality(#f.verifiers, 0)
  later(f.verify_done, false)
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.error, "Run verification outcome is uncertain")
  MiniTest.expect.equality(#f.workers, 1)
  MiniTest.expect.equality(#f.prepared, 1)
end

T["sequences contained workers across the verification continuation"] = function()
  local f = fixture()
  f:start()
  wait(function()
    return #f.workers == 1 and f.workers[1].complete ~= nil
  end)
  MiniTest.expect.equality(f.prepared, { "b-1" })
  local worker = f.workers[1]
  MiniTest.expect.equality(worker.options.permission_policy:evaluate({ kind = "unknown" }), "allow")
  MiniTest.expect.equality(worker.options.env, nil)
  MiniTest.expect.equality(worker.options.launch_request.session_id, "worker-1")
  MiniTest.expect.equality(worker.options.broker_session_id, "worker-1")
  MiniTest.expect.equality(worker.options.start_timeout_ms, 60000)
  worker.complete()
  wait(function()
    return #f.handoffs == 1
  end)
  MiniTest.expect.equality(#f.prepared, 1)
  MiniTest.expect.equality(f.handoffs[1].bead_id, "b-1")
  MiniTest.expect.equality(f.handoffs[1].envelope_digest, DIGEST)
  MiniTest.expect.equality(f.handoffs[1].request_digest == DIGEST, false)
  MiniTest.expect.equality(f.handoffs[1].verification_passed, true)
  MiniTest.expect.equality(f.handoffs[1].verification.detail.execution.steps[1].exit_code, 0)
  local continue = f.verify_done
  later(continue, true)
  later(continue, true)
  wait(function()
    return #f.workers == 2 and f.workers[2].complete ~= nil
  end)
  f.workers[2].complete()
  wait(function()
    return #f.handoffs == 2
  end)
  later(f.verify_done, true)
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.ok, true)
  MiniTest.expect.equality(f.summary.accepted, { "b-1", "b-2" })
  MiniTest.expect.equality(f.summary.failed, {})
  MiniTest.expect.equality(f.runner.executor:inspect().status, "completed")
  MiniTest.expect.equality(#f.verifiers, 2)
  for _, verifier in ipairs(f.verifiers) do
    MiniTest.expect.equality(verifier.options.start_timeout_ms, 60000)
  end
  MiniTest.expect.equality(f.last_run.operation.kind, "run")
end

T["refuses an unapproved list before effects and widened children before launch"] = function()
  local f = fixture()
  f.options.bead_ids = { "outside" }
  local runner, err = require("louiselm.workflow.beads").new(f.options)
  MiniTest.expect.equality(runner, nil)
  MiniTest.expect.equality(err, "Bead is outside the approved list: outside")
  MiniTest.expect.equality(f.calls, {})
  f = fixture()
  f.hold_prepare = true
  f:start()
  wait(function()
    return f.prepare_done ~= nil
  end)
  f.prepared_grant.beads_mutations.issue_ids = { "b-1", "outside" }
  f.prepare_done()
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.error, "worker grant must name only its assigned Bead with the worker role")
  MiniTest.expect.equality(#f.workers, 0)
end

T["requires capacity for a distinct verifier per Bead"] = function()
  local f = fixture()
  f.options.envelope.max_sessions = 3
  local runner, err = require("louiselm.workflow.beads").new(f.options)
  MiniTest.expect.equality(runner, nil)
  MiniTest.expect.equality(err, "Run envelope needs one worker and one verifier Session per Bead")
  MiniTest.expect.equality(f.calls, {})
end

T["rejects plan drift and ordinary verifier authority before staging"] = function()
  local f = fixture()
  f.options.envelope.verification_plan_digest = "sha256:" .. string.rep("b", 64)
  f:start()
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.error, "verification requires the approved plan, baseline and verifier grant")
  MiniTest.expect.equality(#f.workers, 0)
  f = fixture()
  f.hold_prepare = true
  f:start()
  wait(function()
    return f.prepare_done ~= nil
  end)
  f.verifier_grant.commands = { command_digest = DIGEST }
  f.prepare_done()
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.error, "verifier must be a distinct grant without ordinary capabilities")
  MiniTest.expect.equality(#f.workers, 0)
end

T["rejects a mismatched child receipt"] = function()
  local f = fixture()
  f.wrong_digest = true
  f:start()
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.error, "broker returned a mismatched child authorization")
  MiniTest.expect.equality(#f.workers, 0)
end

T["disposal cancels the owned worker and suppresses late completion"] = function()
  local f = fixture()
  f:start()
  wait(function()
    return #f.workers == 1 and f.workers[1].complete ~= nil
  end)
  assert(f.runner:dispose())
  f.workers[1].complete()
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.workers[1].cancelled, 1)
  MiniTest.expect.equality(f.workers[1].disposed, 1)
  MiniTest.expect.equality(f.handoffs, {})
  MiniTest.expect.equality(#f.prepared, 1)
  MiniTest.expect.equality(f.error, "Bead Run disposed")
end

T["disposal during preparation cannot start a late worker"] = function()
  local f = fixture()
  f.hold_prepare = true
  f:start()
  wait(function()
    return f.prepare_done ~= nil
  end)
  assert(f.runner:dispose())
  f.prepare_done()
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(#f.workers, 0)
end

T["real ACP permission requests complete without a human event"] = function()
  local f = fixture()
  local root = nvim.fn.getcwd()
  local api = assert(require("louiselm.session").new({
    codex = {
      provider = "test-service",
      command = nvim.v.progpath,
      args = {
        "--headless",
        "--noplugin",
        "-u",
        root .. "/tests/mock/init.lua",
        "-c",
        "lua require('louiselm.dev.mock_agent').run()",
      },
      env = { LOUISELM_MOCK_MODE = "permission" },
    },
  }))
  MiniTest.finally(function()
    api:dispose()
  end)
  local permissions = 0
  f.options.session_api = {
    create_session = function(_, name, options, ready)
      -- Only the privileged process boundary is doubled. Keep the controller's
      -- real permission policy and Session lifecycle over the offline ACP peer.
      local opts = nvim.tbl_extend("force", {}, options, { cwd = root })
      opts.launch_request, opts.broker_session_id = nil, nil
      opts.on_event = function(event)
        if event.type == "permission_requested" then
          permissions = permissions + 1
        end
      end
      return api:create_session(name, opts, ready)
    end,
  }
  f.options.on_worker = function(result, continue)
    MiniTest.expect.equality(result.error, nil)
    f.handoffs[#f.handoffs + 1] = result
    continue(true)
  end
  f:start()
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.ok, true)
  MiniTest.expect.equality(#f.handoffs, 2)
  MiniTest.expect.equality(permissions, 0)
end

T["worker failure gets one broker comment and the Run continues"] = function()
  local f = fixture()
  f:start()
  wait(function()
    return #f.workers == 1 and f.workers[1].complete ~= nil
  end)
  -- Stock loopback 502 in stock_failed_prompt_spends_one_attempt. The paid
  -- observation proves a failed peer response, not the category or status.
  f.workers[1].session_failure = { severity = "error", category = "service", title = "private worker output" }
  f.workers[1].complete("private worker output")
  wait(function()
    return #f.handoffs == 1
  end)
  MiniTest.expect.equality(f.handoffs[1].error, "service")
  later(f.verify_done, false, "verification refused")
  wait(function()
    return f.workers[2] and f.workers[2].complete
  end)
  MiniTest.expect.equality(f.prepared, { "b-1", "b-2" })
  MiniTest.expect.equality(#f.failure_requests, 1)
  MiniTest.expect.equality(f.failure_requests[1].bead_id, "b-1")
  MiniTest.expect.equality(f.failure_requests[1].observation_ids, { "turn-1" })
  MiniTest.expect.equality(f.failure_requests[1].worker_cause, "service")
  MiniTest.expect.equality(nvim.inspect(f.failure_requests):find("private", 1, true), nil)
  f.workers[2].complete()
  wait(function()
    return #f.handoffs == 2
  end)
  later(f.verify_done, true)
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.ok, true)
  MiniTest.expect.equality(f.summary.accepted, { "b-2" })
  MiniTest.expect.equality(f.summary.failed[1].bead_id, "b-1")
  MiniTest.expect.equality(f.summary.failed[1].comment_operation_id, "11111111-2222-4333-8444-555555555555")
  MiniTest.expect.equality(f.summary.text:find("b-1", 1, true) ~= nil, true)
  MiniTest.expect.equality(nvim.inspect(f.summary):find("private", 1, true), nil)
  assert(f.summary.text:find("worker_failed; observations: turn-1; ACP cause: service", 1, true))
end

T["untyped errors and retry warnings cannot supply a worker cause"] = function()
  local f = fixture()
  f.options.on_worker = function(result, continue)
    MiniTest.expect.equality(result.error, "prompt_failed")
    continue(false)
  end
  f:start()
  for index, failure in ipairs({
    { severity = "warning", category = "limit" },
    { severity = "error", category = "private response body" },
  }) do
    wait(function()
      return f.workers[index] and f.workers[index].complete
    end)
    failure.id = "error"
    failure.revision = 1
    failure.title = "private response"
    f.workers[index].session_failure = assert(require("louiselm.session.validation").session_failure({
      jetbrains = { air = { version = 1, sessionFailure = failure } },
    }))
    f.workers[index].complete("private prompt and credentials")
  end
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(#f.failure_requests, 2)
  MiniTest.expect.equality(nvim.inspect(f.summary):find("private", 1, true), nil)
  for _, report in ipairs(f.failure_requests) do
    MiniTest.expect.equality(report.worker_cause, "prompt_failed")
  end
end

T["a durable Provider hold stops the Run before another child"] = function()
  for _, reason in ipairs({ "exhausted", "expired" }) do
    local f = fixture()
    f.options.on_worker = function(_, continue)
      continue(false)
    end
    f:start()
    wait(function()
      return f.workers[1] and f.workers[1].complete
    end)
    -- Captured Run 1405a0d6, live-ready-20261020.4E1JBs/audit.jsonl:
    -- durable exhausted hold -> worker prompt error -> successor authorization.
    -- Expired uses the same typed boundary; it was not observed in that capture.
    f.provider_hold = {
      run_id = f.options.envelope.run_id,
      reason = reason,
      held_at_ms = 1792490237790,
    }
    f.workers[1].complete("exceeded retry limit, last status: 429 Too Many Requests")
    wait(function()
      return f.finished == 1 or #f.workers > 1
    end)
    MiniTest.expect.equality(f.finished, 1)
    MiniTest.expect.equality(f.ok, false)
    MiniTest.expect.equality(f.error, "Run Provider budget " .. reason .. "; explicit operator action required")
    MiniTest.expect.equality(f.runner.status, "held")
    MiniTest.expect.equality(f.runner.run.status, "parked")
    MiniTest.expect.equality(f.summary.provider_hold, f.provider_hold)
    MiniTest.expect.equality(f.summary.failed, {})
    MiniTest.expect.equality(f.failure_requests, nil)
    MiniTest.expect.equality(f.prepared, { "b-1" })
    MiniTest.expect.equality(#f.workers, 1)
    MiniTest.expect.equality(#f.verifiers, 0)
    MiniTest.expect.equality(f.workers[1].disposed, 0)
  end
end

T["an upstream 429 without a broker hold remains an ordinary worker failure"] = function()
  local f = fixture()
  f.options.on_worker = function(_, continue)
    continue(false)
  end
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  f.workers[1].complete("429 Too Many Requests")
  wait(function()
    return f.workers[2] and f.workers[2].complete
  end)
  MiniTest.expect.equality(f.runner.status, "active")
  MiniTest.expect.equality(#f.failure_requests, 1)
end

T["malformed or foreign Provider status cannot advance a Run"] = function()
  for _, mutation in ipairs({
    function(status)
      status.run_id = "other"
    end,
    function(status)
      status.envelope_digest = "sha256:" .. string.rep("b", 64)
    end,
    function(status)
      status.hold = nil
    end,
    function(status)
      status.hold = { run_id = "other", reason = "exhausted", held_at_ms = 1 }
    end,
    function(status)
      status.hold.reason = "429"
    end,
    function(status)
      status.hold.held_at_ms = -1
    end,
  }) do
    local f = fixture()
    f.provider_status = {
      kind = "provider_status",
      run_id = f.options.envelope.run_id,
      envelope_digest = DIGEST,
      hold = { run_id = f.options.envelope.run_id, reason = "exhausted", held_at_ms = 1 },
    }
    mutation(f.provider_status)
    f:start()
    wait(function()
      return f.workers[1] and f.workers[1].complete
    end)
    f.workers[1].complete()
    wait(function()
      return f.finished == 1
    end)
    MiniTest.expect.equality(f.error, "Control broker returned invalid Provider status")
    MiniTest.expect.equality(#f.verifiers, 0)
    MiniTest.expect.equality(#f.workers, 1)
  end
end

T["a hold arriving after the status check still prevents verifier launch"] = function()
  local f = fixture()
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  f.child_hold = { run_id = f.options.envelope.run_id, reason = "exhausted", held_at_ms = 1 }
  f.workers[1].complete()
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.runner.status, "held")
  MiniTest.expect.equality(#f.verifiers, 0)
  MiniTest.expect.equality(f.summary.provider_hold, f.child_hold)
end

T["a Provider hold reaches the operator while the worker prompt remains pending"] = function()
  local f = fixture()
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  f.provider_hold = { run_id = f.options.envelope.run_id, reason = "exhausted", held_at_ms = 1 }
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.runner.status, "held")
  MiniTest.expect.equality(f.workers[1].cancelled, 1)
  MiniTest.expect.equality(f.workers[1].disposed, 0)
  f.workers[1].complete("late cancellation")
  nvim.wait(20, function()
    return false
  end, 1)
  MiniTest.expect.equality(f.finished, 1)
  MiniTest.expect.equality(#f.workers, 1)
  MiniTest.expect.equality(#f.verifiers, 0)
end

T["failed command is reported, commented and advances the next Bead"] = function()
  local f = fixture()
  f.fail_verification = true
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  f.workers[1].complete()
  wait(function()
    return #f.handoffs == 1
  end)
  MiniTest.expect.equality(f.handoffs[1].verification.detail.execution.steps[1].exit_code, 7)
  MiniTest.expect.equality(f.handoffs[1].verification_passed, false)
  later(f.verify_done, true)
  wait(function()
    return f.workers[2] and f.workers[2].complete
  end)
  MiniTest.expect.equality(f.failure_requests[1].outcome, "verification_failed")
  MiniTest.expect.equality(f.failure_requests[1].observation_ids, { "turn-1", "verify-observation-1" })
  f.workers[2].complete()
  wait(function()
    return #f.handoffs == 2
  end)
  later(f.verify_done, true)
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.ok, true)
  MiniTest.expect.equality(f.summary.failed[1].outcome, "verification_failed")
end

T["operator rejection is commented and a lost comment result stops without retry"] = function()
  local f = fixture()
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  f.workers[1].complete()
  wait(function()
    return #f.handoffs == 1
  end)
  later(f.verify_done, false)
  wait(function()
    return f.workers[2] and f.workers[2].complete
  end)
  MiniTest.expect.equality(f.failure_requests[1].outcome, "rejected")
  f.unknown_comment = true
  f.workers[2].complete("failed after rejection")
  wait(function()
    return #f.handoffs == 2
  end)
  later(f.verify_done, false)
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.ok, false)
  MiniTest.expect.equality(f.error, "broker Bead failure comment is not confirmed")
  MiniTest.expect.equality(#f.failure_requests, 2)
  MiniTest.expect.equality(f.summary.failed[1].outcome, "rejected")
  MiniTest.expect.equality(#f.summary.failed, 2)
  MiniTest.expect.equality(f.summary.failed[2].comment_status, "unconfirmed")
  MiniTest.expect.equality(f.summary.text:find("unconfirmed comment", 1, true) ~= nil, true)
end

T["spent verification with a lost reply stays unknown and is not replayed"] = function()
  local f = fixture()
  f.unknown_verification = true
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  f.workers[1].complete()
  wait(function()
    return #f.handoffs == 1
  end)
  MiniTest.expect.equality(f.handoffs[1].verification.state, "unknown")
  MiniTest.expect.equality(f.run_calls, 1)
  later(f.verify_done, true)
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.error, "Run verification outcome is uncertain")
end

T["accepted promotion commits before the next Bead snapshots the new HEAD"] = function()
  local f = fixture()
  local first_head = string.rep("a", 40)
  f.options.worktree = { path = "/run-worktree", journal_parent = "/journal", head = first_head }
  f.options.on_promotion = function(preview, decide)
    f.preview = preview
    f.decide = decide
  end
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  f.workers[1].complete()
  wait(function()
    return f.verify_done ~= nil
  end)
  f.verify_done(true)
  wait(function()
    return f.decide ~= nil
  end)
  MiniTest.expect.equality(f.commit_calls, nil)
  MiniTest.expect.equality(f.prepared, { "b-1" })
  MiniTest.expect.equality(f.preview.changes.added, { "file" })
  f.decide(true)
  wait(function()
    return f.workers[2] and f.workers[2].complete
  end)
  MiniTest.expect.equality(f.commit_calls, 1)
  MiniTest.expect.equality(f.workers[1].disposed, 1)
  MiniTest.expect.equality(f.stage_requests[1].expected_base_commit, first_head)
  MiniTest.expect.equality(f.stage_requests[2].expected_base_commit, string.rep("b", 40))
  MiniTest.expect.equality(f.prepared_heads, { first_head, string.rep("b", 40) })
  f.decide = nil
  f.workers[2].complete()
  wait(function()
    return #f.handoffs == 2
  end)
  f.verify_done(true)
  wait(function()
    return f.decide ~= nil
  end)
  f.decide(true)
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.summary.branch, "run/" .. f.options.envelope.run_id)
  MiniTest.expect.equality(f.summary.commits["b-1"], string.rep("b", 40))
  MiniTest.expect.equality(f.summary.text:find("Commit b-1: " .. string.rep("b", 40), 1, true) ~= nil, true)
end

T["rejected promotion does not commit and a stale next snapshot refuses"] = function()
  local f = fixture()
  local head = string.rep("a", 40)
  f.options.worktree = { path = "/run-worktree", journal_parent = "/journal", head = head }
  f.options.on_promotion = function(_, decide)
    f.decide = decide
  end
  f.snapshot_wrong = true
  f:start()
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.error, "next Bead snapshot does not match the Run branch HEAD")
  MiniTest.expect.equality(#f.workers, 0)
  local rejected = fixture()
  rejected.options.worktree = { path = "/run-worktree", journal_parent = "/journal", head = head }
  rejected.options.on_promotion = function(_, decide)
    rejected.decide = decide
  end
  rejected:start()
  wait(function()
    return rejected.workers[1] and rejected.workers[1].complete
  end)
  rejected.workers[1].complete()
  wait(function()
    return rejected.verify_done ~= nil
  end)
  rejected.verify_done(true)
  wait(function()
    return rejected.decide ~= nil
  end)
  rejected.decide(false)
  wait(function()
    return #rejected.prepared == 2
  end)
  MiniTest.expect.equality(rejected.commit_calls, nil)
  MiniTest.expect.equality(rejected.prepared_heads, { head, head })
end

T["promotion preview refuses an unsolicited review deadline"] = function()
  local f = fixture()
  f.options.worktree = { path = "/run-worktree", journal_parent = "/journal", head = string.rep("a", 40) }
  f.options.on_promotion = function()
    error("a review deadline must not reach the UI")
  end
  f.preview_with_deadline = true
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  f.workers[1].complete()
  wait(function()
    return f.verify_done ~= nil
  end)
  f.verify_done(true)
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.error, "Run promotion returned a mismatched preview")
  MiniTest.expect.equality(f.commit_calls, nil)
end

T["promotion refusals stop before another snapshot and expose only structured safe messages"] = MiniTest.new_set({
  parametrize = {
    {
      nvim.json.encode({
        schema = "louiselm.run-promotion-error/1",
        message = "promotion preview expired; no changes applied",
      }),
      "Run promotion commit refused: promotion preview expired; no changes applied",
    },
    {
      nvim.json.encode({
        schema = "louiselm.run-promotion-error/1",
        message = "promotion applied but Git commit failed; inspect worktree",
      }),
      "Run promotion commit refused: promotion applied but Git commit failed; inspect worktree",
    },
    { "private unstructured diagnostic", "Run promotion commit outcome unavailable; inspect state before any retry" },
    {
      nvim.json.encode({ schema = "wrong-schema", message = "private diagnostic" }),
      "Run promotion commit outcome unavailable; inspect state before any retry",
    },
    {
      nvim.json.encode({ schema = "louiselm.run-promotion-error/1", message = "unsafe\ncontrol character" }),
      "Run promotion commit outcome unavailable; inspect state before any retry",
    },
  },
})

T["promotion refusals stop before another snapshot and expose only structured safe messages"]["commit"] = function(
  stderr,
  expected
)
  local f = fixture()
  f.options.worktree = { path = "/run-worktree", journal_parent = "/journal", head = string.rep("a", 40) }
  f.options.on_promotion = function(_, decide)
    decide(true)
  end
  f.fail_promotion_commit = true
  f.promotion_stderr = stderr
  f:start()
  wait(function()
    return f.workers[1] and f.workers[1].complete
  end)
  f.workers[1].complete()
  wait(function()
    return f.verify_done ~= nil
  end)
  f.verify_done(true)
  wait(function()
    return f.finished == 1
  end)
  MiniTest.expect.equality(f.error, expected)
  MiniTest.expect.equality(f.prepared, { "b-1" })
  MiniTest.expect.equality(f.summary.accepted, {})
  MiniTest.expect.equality(f.summary.commits, {})
  MiniTest.expect.equality(f.commit_calls, 1)
end

return T
