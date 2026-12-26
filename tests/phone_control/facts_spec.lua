local MiniTest = require("mini.test")
local Projection = require("louiselm.phone_control.projection")
local Validation = require("louiselm.session.validation")
local Gates = require("louiselm.permission.gates")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local facts =
  nvim.json.decode(table.concat(nvim.fn.readfile("android/app/src/test/resources/phone-session-facts.json"), "\n"))
local equal = MiniTest.expect.equality
local T = MiniTest.new_set()

T["Session context uses the winbar percentage and only valid counts"] = function()
  equal(Projection.context(Validation.usage_update(facts.context)), facts.context)
  local context = assert(Validation.usage_update({ used = 85, size = 200 }))
  context.stale = true
  equal(Projection.context(context), { used = 85, size = 200, percent = 42, stale = true })
  equal(Projection.context(nil), nil)
  context.size = 0
  equal(Projection.context(context), nil)
end

T["Agent allowances follow winbar selection and freshness"] = function()
  local state = {
    agent = "mock",
    status = "fresh",
    snapshot = {
      default_bucket_id = "mock",
      buckets = {
        { id = "mock", windows = { { duration_mins = 300, used_percent = 68, resets_at = 5800 } } },
      },
    },
  }
  equal(Projection.limits(state, 1000), facts.limits)
  state.status = "stale"
  equal(Projection.limits(state, 1000), { status = "stale", summary = facts.limits.summary })
  state.snapshot.buckets[2] = { id = "extra", state = "exhausted", windows = {} }
  equal(Projection.limits(state, 1000).summary, "extra · exhausted")
  state.snapshot.default_bucket_id = nil
  state.snapshot.buckets[1].state = "available"
  equal(Projection.limits(state, 1000).summary, "mock · " .. facts.limits.summary .. " · extra exhausted")
  equal(Projection.limits(nil), { status = "unknown" })
  for _, status in ipairs({ "unsupported", "unavailable", "unlimited", "loading" }) do
    equal(Projection.limits({ agent = "mock", status = status }), { status = status })
  end
end

T["command and explanation are complete or read-only"] = function()
  local function project(command, reason, kind)
    local data = {
      request_id = 1,
      policy_decision = "ask",
      toolCall = { kind = kind or "execute", title = "Run tests", rawInput = { command = command } },
      _meta = { jetbrains = { air = { version = 1, permission = { version = 1, description = reason } } } },
      options = { { optionId = "allow", name = "Allow once" }, { optionId = "reject", name = "Reject" } },
    }
    data.operation = Gates.from_acp(data)
    return Projection.permission(data)
  end
  local argv = nvim.json.decode(facts.permission.command)
  equal(project(argv, facts.permission.reason), facts.permission)
  equal(project(argv).incomplete, false)
  local long = string.rep("printf '界' && ", 400) .. "true"
  equal(project(long).command, nvim.json.encode({ long }))
  equal(project({ "  " }).incomplete, true)
  local edit = project(nil, "Edit the tests", "edit")
  equal({ edit.incomplete, edit.reason, edit.kind }, { false, "Edit the tests", "other" })
  local unfamiliar = project(argv, nil, "unknown")
  equal({ unfamiliar.command, unfamiliar.incomplete }, { facts.permission.command, false })
  for _, cmd in ipairs({ false, {}, { "ok", 12 }, { "a\0b" }, string.rep("x", 8192) }) do
    equal(project(cmd).incomplete, true)
    equal(project(cmd).command, nil)
  end
  equal(project(nil).incomplete, true)
  equal(project(argv, string.rep("x", 8193)).incomplete, true)
  equal(project(argv, 42).incomplete, true)
end

-- Shapes recorded from claude-agent-acp and codex-acp in December 2026.
T["real Agent command requests can be answered"] = function()
  for _, input in ipairs({
    { command = "git push | cat", description = "Publish the branch" },
    { command = "git push | cat", cwd = "/work/tests" },
  }) do
    local data = {
      toolCall = { toolCallId = "tool", title = "git push | cat", rawInput = input },
      options = { { optionId = "allow", name = "Allow once" }, { optionId = "reject", name = "Reject" } },
    }
    -- Policy matches the command only in the Session's own directory. The
    -- phone shows it either way.
    for workspace, kind in pairs({ ["/work/tests"] = "command", ["/work/other"] = input.cwd and "unknown" or "command" }) do
      data.operation = Gates.from_acp(data, workspace)
      equal(data.operation.kind, kind)
      local shown = Projection.permission(data)
      equal({ shown.kind, shown.command, shown.incomplete }, { "command", '["git push | cat"]', false })
    end
  end
end

return T
