-- Invoked only by the private-mount disposable-VM Rust fixture. Authorization,
-- launching, ACP permission replies and supervisor cleanup are production paths.
-- Capture admission/attachment is doubled here; its real CLI has separate gates.
---@diagnostic disable-next-line: undefined-global -- Neovim standalone fixture.
local nvim = vim
nvim.opt.rtp:prepend(nvim.fn.getcwd())
local Workflow = require("louiselm.workflow")
local input = nvim.json.decode(table.concat(nvim.fn.readfile(nvim.env.LOUISELM_BEADS_FIXTURE), "\n"))
local index = assert(tonumber(nvim.env.LOUISELM_BEADS_CASE), "explicit installed case")
local case = assert(input.cases[index], "selected installed case")
local delayed_promotion = nvim.env.LOUISELM_TEST_PROMOTION_DELAY == "1"
local startup_failure = nvim.env.LOUISELM_TEST_STARTUP_FAILURE == "1"
local saved_refresh = nvim.env.LOUISELM_TEST_SAVED_REFRESH == "1"
local saved_review = nvim.env.LOUISELM_TEST_SAVED_REVIEW == "1"
if startup_failure then
  case.envelope.bead_scope.issue_ids = { case.bead_id, "startup-successor" }
  table.sort(case.envelope.bead_scope.issue_ids)
  case.envelope.bead_scope.max_mutations = 2
  case.envelope.max_sessions = 4
end
local function now_ms()
  local seconds, micros = nvim.uv.gettimeofday()
  return seconds * 1000 + math.floor(micros / 1000)
end
if index == 1 then
  -- Live Run fddd29b9 (1uqo1) reached export with almost three hours left.
  -- Keep the real broker/supervisor operation limits in this offline regression.
  case.envelope.expires_at_ms = now_ms() + 10800000
end
print("installed verification case " .. index)
local completed, failure, observed = false, nil, false
local exited, refused, unsubscribe
if index == 3 then
  -- The fixture exits on refusal. Only the Session sees the process error.
  unsubscribe = require("louiselm.session.registry").observe_sessions(function(session, present)
    if present then
      session:on(function(event)
        if event.type == "permission_requested" then
          -- Let the worker terminate before failing the gate.
          failure = "unapprovable request must not ask for a human decision"
          assert(event.respond({ outcome = { outcome = "cancelled" } }))
        elseif event.type == "error" and event.data.message:match("^agent process exited with code (%d+)") == "1" then
          exited = session
        end
      end)
    end
  end)
end
local reviewed
local function capture_review(phase, extra)
  local env = {
    LOUISELM_TEST_REVIEW_ROOT = nvim.env.XDG_STATE_HOME,
    LOUISELM_TEST_REVIEW_PHASE = phase,
  }
  if nvim.env.LOUISELM_TEST_SEND_COEXIST == "1" then
    env.LOUISELM_TEST_SEND_COEXIST = "1"
    env.LOUISELM_TEST_NVIM = nvim.env.LOUISELM_TEST_NVIM
    env.LOUISELM_TEST_CAPTURE = nvim.env.LOUISELM_TEST_CAPTURE
    env.LOUISELM_TEST_LUA_ROOT = nvim.env.LOUISELM_TEST_LUA_ROOT
  end
  for key, value in pairs(extra) do
    env[key] = value
  end
  local gate = nvim
    .system({
      assert(nvim.env.LOUISELM_TEST_CAPTURE_TEST),
      "phone_control::http::installed_saved_review::installed_saved_review",
      "--exact",
      "--ignored",
      "--nocapture",
    }, { env = env, clear_env = true, text = true })
    :wait()
  assert(gate.code == 0 and gate.stdout:find("1 passed", 1, true), gate.stderr .. gate.stdout)
  return gate.stdout
end
local controller = assert(Workflow.new_bead_executor({
  agent_id = "agent",
  envelope = case.envelope,
  bead_ids = startup_failure and { case.bead_id, "startup-successor" } or delayed_promotion and {
    case.bead_id,
    "promotion-successor",
  } or index >= 6 and { case.bead_id, "held-successor" } or { case.bead_id },
  worktree = index == 4 and { path = case.worktree, journal_parent = case.journal_parent, head = case.base_commit }
    or nil,
  on_promotion = index == 4
      and function(preview, decide)
        assert(preview.schema == "louiselm.run-promotion-preview/1")
        assert(preview.selection.expected_head == case.base_commit)
        assert(nvim.deep_equal(preview.changes.added, { saved_review and "review-pages.txt" or "accepted.txt" }))
        assert(#require("louiselm.session").exit_verdict() == 0, "saved workers must already be released")
        nvim.fn.writefile({}, case.saved_ready)
        assert(
          nvim.wait(30000, function()
            return nvim.uv.fs_stat(case.saved_cleaned) ~= nil
          end, 10),
          "expired Session cleanup did not finish"
        )
        local inspected = nvim
          .system({ "louiselm-control", "promotion", "inspect", "--json" }, {
            stdin = nvim.json.encode({ result_id = preview.selection.request_id }),
            text = true,
          })
          :wait()
        assert(inspected.code == 0, "saved result inspection must work after producer Disposal")
        local saved = nvim.json.decode(inspected.stdout).result
        assert(saved.request.request_id == preview.selection.request_id and saved.discarded == false)
        if saved_review then
          assert(saved.selection.producer_session_id == case.grant.request.session_id)
        end
        assert(saved.verification.execution.cleanup_proven == true)
        assert(preview.selection.expires_at_ms == nil, "saved review must have no deadline")
        if saved_review then
          nvim.defer_fn(function()
            local ok, err = pcall(function()
              assert(now_ms() >= case.envelope.expires_at_ms, "original Run must have expired")
              local output = capture_review("review", {
                LOUISELM_TEST_REVIEW_RESULT = preview.selection.request_id,
                LOUISELM_TEST_REVIEW_EXPIRES_MS = string.format("%.0f", case.envelope.expires_at_ms),
                LOUISELM_TEST_REVIEW_DECISION = nvim.env.LOUISELM_TEST_REVIEW_DECISION or "pending",
                LOUISELM_TEST_REVIEW_APPROVAL = preview.approval_digest,
              })
              assert(output:find("SAVED_REVIEW_INSTALLED_HTTP_PASSED", 1, true), output)
              if nvim.env.LOUISELM_TEST_SEND_COEXIST == "1" then
                for _, marker in ipairs({
                  "SEND_SAVED_BEFORE_PASSED",
                  "SEND_SAVED_AFTER_PASSED",
                  "SEND_SAVED_RESTART_PASSED",
                  "SEND_SAVED_COEXISTENCE_PASSED",
                }) do
                  assert(output:find(marker, 1, true), output)
                  print(marker)
                end
              end
              local decision = nvim.env.LOUISELM_TEST_REVIEW_DECISION or "pending"
              if decision ~= "pending" then
                local marker = "SAVED_REVIEW_INSTALLED_DECISION_" .. decision:upper()
                assert(output:find(marker, 1, true), output)
                print(marker)
              end
              print("SAVED_REVIEW_INSTALLED_HTTP_PASSED")
            end)
            if not ok then
              failure = err
              if nvim.env.LOUISELM_TEST_SEND_COEXIST == "1" then
                nvim.fn.writefile({}, nvim.env.XDG_STATE_HOME .. "/coexist-abort")
              end
            end
            decide(nil, "leave saved review pending")
          end, math.max(1, case.envelope.expires_at_ms - now_ms() + 50))
          return
        end
        if saved_refresh then
          local refresh = dofile("tests/workflow/installed_refresh.lua")
          refresh(case, preview, saved, function(err)
            failure = err
            decide(nil, "refresh fixture finished without continuing the expired Run")
          end)
          return
        end
        local function promotion(verb, payload)
          return nvim
            .system({ "louiselm-control", "promotion", verb, "--json" }, {
              stdin = nvim.json.encode(payload),
              text = true,
            })
            :wait()
        end
        local rules = nvim.fn.readfile(case.plan, "b")
        assert(nvim.uv.fs_chmod(case.plan, 420))
        local changed = nvim.deepcopy(rules)
        changed[#changed] = changed[#changed] .. " "
        nvim.fn.writefile(changed, case.plan, "b")
        local refused =
          promotion("commit", { result_id = preview.selection.request_id, approval_digest = preview.approval_digest })
        assert(
          refused.code == 1
            and nvim.json.decode(refused.stderr).message == "verification rules changed; refresh required"
        )
        nvim.fn.writefile(rules, case.plan, "b")
        assert(nvim.uv.fs_chmod(case.plan, 292))
        local reopened = promotion("preview", { result_id = preview.selection.request_id })
        assert(reopened.code == 0, reopened.stderr)
        assert(
          nvim.json.decode(reopened.stdout).approval_digest == preview.approval_digest,
          "fresh transport must preserve exact review identity"
        )
        reviewed =
          { id = preview.selection.request_id, approval = preview.approval_digest, verification = saved.verification }
        if delayed_promotion then
          nvim.defer_fn(function()
            assert(now_ms() >= case.envelope.expires_at_ms)
            decide(true)
          end, math.max(1, case.envelope.expires_at_ms - now_ms() + 50))
        else
          decide(true)
        end
      end
    or nil,
  system = function(argv, options, done)
    if argv[1] == "louiselm-capture" then
      nvim.schedule(function()
        done({ code = 0, stdout = '{"token":"fixture-capture-only"}', stderr = "" })
      end)
      return nil
    end
    if index >= 6 and argv[2] == "run" then
      local request = nvim.json.decode(options.stdin)
      local inject = index == 6 and request.kind == "provider_status"
        or index == 7 and request.kind == "session" and request.grant.role == "fixed_verifier"
      if inject then
        nvim.fn.writefile({}, case.hold_ready)
        local deadline = nvim.uv.hrtime() + 10000000000
        local function published()
          if nvim.uv.fs_stat(case.hold_published) then
            nvim.system(argv, options, done)
          elseif nvim.uv.hrtime() >= deadline then
            done({ code = 1, stdout = "", stderr = "fixture hold publication timed out" })
          else
            nvim.defer_fn(published, 10)
          end
        end
        published()
        return nil
      end
    end
    return nvim.system(argv, options, done)
  end,
  prepare = function(id, done, expected_head)
    assert(id == case.bead_id)
    if index == 4 then
      assert(expected_head == case.base_commit)
    end
    local function prepared()
      done({
        grant = case.grant,
        base_commit = index == 4 and case.base_commit or nil,
        prompt = index == 3 and "unapprovable"
          or index == 4 and (saved_review and "promote-review-pages" or "promote-fixture")
          or "Complete this offline fixture turn.",
        verification = {
          snapshot = case.snapshot,
          snapshot_digest = case.snapshot_digest,
          plan = case.plan,
          plan_digest = case.plan_digest,
          verifier_grant = case.verifier_grant,
        },
      })
    end
    if index ~= 4 then
      nvim.schedule(prepared)
      return true
    end
    local request = nvim.deepcopy(case.stage_inputs)
    request.expected_base_commit = (case.base_commit:sub(1, 1) == "a" and "b" or "a") .. case.base_commit:sub(2)
    local function stage(input, callback)
      nvim.system({ "louiselm-control", "launch-inputs", "stage", "--json" }, {
        stdin = nvim.json.encode(input),
        text = true,
        cwd = "/",
      }, function(result)
        nvim.schedule(function()
          callback(result)
        end)
      end)
    end
    stage(request, function(stale)
      if saved_review then
        print("SAVED_REVIEW_STALE_HEAD code=" .. tostring(stale.code) .. " stderr=" .. (stale.stderr or ""))
      end
      assert(
        stale.code == 2,
        "stale HEAD must refuse before publication: code=" .. tostring(stale.code) .. " stderr=" .. (stale.stderr or "")
      )
      assert(nvim.json.decode(stale.stderr).error == "invalid_request")
      local function stage_valid()
        stage(case.stage_inputs, function(result)
          if result.code ~= 0 then
            done(nil, "installed broker source staging failed")
            return
          end
          local binding = nvim.json.decode(result.stdout)
          assert(binding.schema == "louiselm.launch-inputs.staged/1")
          assert(binding.manifest_digest == case.grant.request.session_input_manifest_id)
          assert(binding.source_snapshot_digest == case.snapshot_digest)
          assert(binding.source_base_digest == case.stage_inputs.manifest.source_base_digest)
          assert(binding.cache_base_digest == case.stage_inputs.manifest.cache_base_digest)
          assert(binding.base_commit == case.base_commit)
          stage(case.stage_inputs, function(duplicate)
            assert(duplicate.code == 0, "identical immutable inputs must be reusable after remeasurement")
            assert(nvim.deep_equal(nvim.json.decode(duplicate.stdout), binding))
            local changed = nvim.deepcopy(case.stage_inputs)
            changed.cache = changed.snapshot
            stage(changed, function(refused)
              assert(refused.code == 6, "changed incoming cache must refuse reuse")
              assert(nvim.json.decode(refused.stderr).error == "status_unavailable")
              stage(case.stage_inputs, function(retained)
                assert(retained.code == 0 and nvim.deep_equal(nvim.json.decode(retained.stdout), binding))
                prepared()
              end)
            end)
          end)
        end)
      end
      if not saved_review then
        stage_valid()
        return
      end
      nvim.fn.writefile({}, case.stale_check_ready)
      local deadline = nvim.uv.hrtime() + 30000000000
      local function await_stale_check()
        if nvim.uv.fs_stat(case.stale_check_result) then
          local result = nvim.fn.readfile(case.stale_check_result)
          assert(
            #result == 1 and result[1] == "absent",
            "stale HEAD publication check failed: " .. table.concat(result)
          )
          print("SAVED_REVIEW_STALE_INPUTS_UNPUBLISHED")
          stage_valid()
        elseif nvim.uv.hrtime() >= deadline then
          error("stale HEAD publication check timed out")
        else
          nvim.defer_fn(await_stale_check, 10)
        end
      end
      await_stale_check()
    end)
    return true
  end,
  on_worker = function(result, continue)
    assert(result.bead_id == case.bead_id)
    assert(result.envelope_digest ~= result.request_digest)
    if saved_review then
      assert(not result.error, result.error)
      local session = assert(result.session)
      local capabilities = assert(session.client).agent_capabilities
      assert(type(capabilities) == "table")
      local output = capture_review("attach", {
        LOUISELM_TEST_PRODUCER_AGENT = session.state.agent,
        LOUISELM_TEST_PRODUCER_ACP = assert(session.acp_session_id),
        LOUISELM_TEST_PRODUCER_CWD = session.state.working_dir,
        LOUISELM_TEST_PRODUCER_LOAD = capabilities.loadSession == true and "1" or "0",
      })
      assert(output:find("SAVED_REVIEW_PRODUCER_ATTACHED", 1, true), output)
      print("SAVED_REVIEW_PRODUCER_ATTACHED")
    end
    if index == 3 then
      refused = result
      continue(false, result.error)
    else
      if result.error then
        failure = "case " .. index .. ": " .. result.error
        observed = true
        return continue(false, result.error)
      end
      assert(result.verification and result.verification.state == "completed")
      local step = result.verification.detail.execution.steps[1]
      assert(step.state == "completed")
      assert(step.exit_code == (index == 2 and 7 or 0))
      assert(result.verification_passed == (index ~= 2))
      continue(true)
    end
    observed = true
    if index ~= 4 then
      assert(result.session:dispose())
    end
  end,
}))
assert(controller:start(function(ok, err, summary)
  if startup_failure then
    assert(not ok and err:find("worker startup failed", 1, true), err)
    assert(summary.startup_failure.session_id == case.grant.request.session_id)
    assert(summary.startup_failure.phase == "workspace_prepare")
    assert(summary.startup_failure.code == "unavailable")
    assert(summary.startup_failure.next_step == "inspect")
    assert(summary.text:find("workspace_prepare/unavailable", 1, true))
    assert(#controller.run.workers == 1, "no successor worker or verifier may launch")
    assert(#summary.accepted == 0 and #summary.failed == 0 and not observed)
    completed = true
    return
  end
  if saved_refresh or saved_review then
    assert(not ok and #summary.accepted == 0, "refresh must not continue the original Run")
    completed = true
    return
  end
  if delayed_promotion then
    assert(ok and controller.status == "completed", err)
    assert(#summary.accepted == 1 and #summary.failed == 0 and summary.commits[case.bead_id])
    assert(#controller.run.workers == 2, "expiry must not start a successor")
    completed = true
    return
  end
  if index >= 6 then
    assert(not ok and controller.status == "held", err)
    assert(controller.run.status == "parked")
    assert(summary.provider_hold.reason == "exhausted")
    assert(#controller.run.workers == 1, "no successor worker or verifier may launch")
    assert(#summary.accepted == 0 and #summary.failed == 0)
    assert(not observed, "held Run must not reach the ordinary worker-failure continuation")
    completed = true
    return
  end
  if not ok then
    failure = err or "unexpected Run outcome"
  end
  if summary then
    if
      #summary.accepted ~= ((index == 1 or index == 4) and 1 or 0)
      or #summary.failed ~= ((index == 1 or index == 4) and 0 or 1)
      or (index == 4 and not (summary.commits[case.bead_id] or ""):match("^[0-9a-f]+$"))
    then
      failure = failure or nvim.inspect({ err = err, summary = summary })
    end
  end
  completed = true
end))
local finished = nvim.wait((saved_refresh or saved_review) and 240000 or 90000, function()
  return completed
end, 10)
if unsubscribe then
  unsubscribe()
end
local disposed, dispose_error = controller:dispose()
assert(disposed, dispose_error)
assert(finished, "installed Lua controller timed out")
assert(not failure, failure)
if index == 3 then
  assert(refused and exited and exited == refused.session, "unapprovable request must cause the fixture to exit")
  assert(refused.error == "prompt_failed", "worker exit must report only the bounded fallback")
  assert(refused.verification == nil, "failed worker must skip verification")
  local failed = assert(controller.summary.failed[1])
  assert(failed.outcome == "worker_failed" and failed.worker_cause == "prompt_failed")
end
if reviewed then
  local repeated = nvim
    .system({ "louiselm-control", "promotion", "commit", "--json" }, {
      stdin = nvim.json.encode({ result_id = reviewed.id, approval_digest = reviewed.approval }),
      text = true,
    })
    :wait()
  assert(repeated.code == 0, repeated.stderr)
  assert(nvim.json.decode(repeated.stdout).commit == controller.summary.commits[case.bead_id])
  local inspection = nvim
    .system({ "louiselm-control", "promotion", "inspect", "--json" }, {
      stdin = nvim.json.encode({ result_id = reviewed.id }),
      text = true,
    })
    :wait()
  assert(inspection.code == 0, inspection.stderr)
  local saved = nvim.json.decode(inspection.stdout).result
  assert(nvim.deep_equal(saved.verification, reviewed.verification), "unchanged evidence must be reused, not rerun")
  assert(saved.accepted.commit == controller.summary.commits[case.bead_id] and saved.application.state == "Completed")
end
assert(
  startup_failure or saved_refresh or saved_review or index >= 6 or observed,
  "installed Lua controller did not report worker result for case " .. index
)
print("installed Lua Bead executor case " .. index .. " complete")
