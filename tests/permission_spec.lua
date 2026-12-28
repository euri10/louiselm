local MiniTest = require("mini.test")
local Permission = require("louiselm.permission")

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim
local T = MiniTest.new_set()

T["policy"] = MiniTest.new_set()

T["policy"]["defaults to asking a human"] = function()
  local policy = assert(Permission.policy())

  MiniTest.expect.equality(policy.name, "ask-human")
  MiniTest.expect.equality(Permission.gates.file_edit(policy, "/tmp/file.lua"), "ask")
  MiniTest.expect.equality(Permission.gates.command(policy, { "git", "status" }), "ask")
end

T["policy"]["rejects unknown policy names"] = function()
  local policy, err = Permission.policy("always")

  MiniTest.expect.equality(policy, nil)
  MiniTest.expect.equality(err, "permission policy must be one of: ask-human, auto-approve-scoped")
end

T["policy"]["auto-approves only scoped operations"] = function()
  local policy = assert(Permission.policy("auto-approve-scoped", {
    paths = { "/tmp/project" },
    commands = { { "git", "status" } },
  }))

  MiniTest.expect.equality(Permission.gates.file_edit(policy, "/tmp/project/lua/init.lua"), "allow")
  MiniTest.expect.equality(Permission.gates.file_edit(policy, "/tmp/project/../other/init.lua"), "deny")
  MiniTest.expect.equality(Permission.gates.file_edit(policy, "/tmp/other/init.lua"), "deny")
  MiniTest.expect.equality(Permission.gates.command(policy, { "git", "status" }), "allow")
  MiniTest.expect.equality(Permission.gates.command(policy, { "git", "push" }), "deny")
end

T["policy"]["does not coerce invalid operations"] = function()
  local policy = assert(Permission.policy())
  local decision, err = Permission.gates.command(policy, "git status")

  MiniTest.expect.equality(decision, nil)
  MiniTest.expect.equality(err, "permission command must be a dense array of strings")
end

T["policy"]["accepts ACP command strings for human review"] = function()
  local policy = assert(Permission.policy())
  local request = Permission.gates.from_acp({
    toolCall = { kind = "execute", rawInput = { command = "git status" } },
  })
  local decision, err = Permission.gates.check(policy, request)

  MiniTest.expect.equality(decision, "ask")
  MiniTest.expect.equality(err, nil)
end

T["policy"]["keeps command-less ACP execution askable without granting command scope"] = function()
  local scoped = assert(Permission.auto_approve_scoped({ commands = { { "git", "status" } } }))
  local automatic = {
    evaluate = function()
      return "allow"
    end,
  }
  for _, kind in ipairs({ "execute", "command", "shell" }) do
    local request = Permission.gates.from_acp({ toolCall = { kind = kind, status = "pending" } })
    MiniTest.expect.equality(request, { kind = "unknown" })
    MiniTest.expect.equality(Permission.gates.check(Permission.ask_human(), request), "ask")
    MiniTest.expect.equality(Permission.gates.check(scoped, request), "deny")
    MiniTest.expect.equality(Permission.gates.check(automatic, request), "allow")
  end
end

T["policy"]["rejects supplied malformed ACP commands instead of treating them as absent"] = function()
  for _, key in ipairs({ "command", "argv", "CommandLine" }) do
    for _, value in ipairs({ false, 42, "", { "git", [3] = "status" }, { "git", false } }) do
      local request = Permission.gates.from_acp({ toolCall = { kind = "execute", rawInput = { [key] = value } } })
      local decision, err = Permission.gates.check(Permission.ask_human(), request)
      MiniTest.expect.equality(decision, nil)
      MiniTest.expect.equality(err, "permission command must be a dense array of strings")
    end
  end
  local request = Permission.gates.from_acp({
    toolCall = { kind = "execute", rawInput = { command = false, argv = { "git", "status" } } },
  })
  MiniTest.expect.equality(Permission.gates.check(Permission.ask_human(), request), nil)
end

T["policy"]["accepts Antigravity CommandLine without splitting shell text"] = function()
  -- Antigravity ACP 1.1.1, Session d04b77b3-6061-4a74-9f01-8a3f9ef67155:
  -- ~/.local/state/acp-llm-adapter/proxy/sessions/<session-id>/log.jsonl,
  -- session/request_permission. Shape captured; compound text is a safety case.
  local data = {
    toolCall = {
      kind = "execute",
      rawInput = { CommandLine = "pwd", Cwd = "/tmp/louiselm-antigravity.KEcmf0", WaitMsBeforeAsync = 5000 },
    },
  }
  local workspace = data.toolCall.rawInput.Cwd
  local request = Permission.gates.from_acp(data, workspace)
  MiniTest.expect.equality(request.command, { "pwd" })
  MiniTest.expect.equality(Permission.gates.check(Permission.ask_human(), request), "ask")
  MiniTest.expect.equality(data.toolCall.rawInput.CommandLine, "pwd")

  local scoped = assert(Permission.auto_approve_scoped({ commands = { { "pwd" } } }))
  MiniTest.expect.equality(Permission.gates.check(scoped, request), "allow")
  MiniTest.expect.equality(Permission.gates.from_acp(data, "/work/other").kind, "unknown")
  MiniTest.expect.equality(Permission.gates.from_acp(data).kind, "unknown")
  data.toolCall.rawInput.CommandLine = "pwd && echo unapproved"
  request = Permission.gates.from_acp(data, workspace)
  MiniTest.expect.equality(request.command, { "pwd && echo unapproved" })
  MiniTest.expect.equality(Permission.gates.check(scoped, request), "deny")
end

-- Shapes recorded from Claude ACP 0.120.1 and Codex ACP 2.18.0 on 26 December
-- 2026 (field names only, invented values): no kind, one shell string.
T["policy"]["matches the whole shell string of a request without a tool kind"] = function()
  local scoped = assert(Permission.auto_approve_scoped({ commands = { { "git status" } } }))
  local function decide(raw, extra)
    local tool = nvim.tbl_extend("force", { toolCallId = "a", title = "Run", rawInput = raw }, extra or {})
    local request = Permission.gates.from_acp({ toolCall = tool }, "/work/maps")
    return request.kind, Permission.gates.check(scoped, request)
  end
  for _, raw in ipairs({
    { command = "git status", description = "Show changes" },
    { command = "git status", description = "Show changes", timeout = 1000 },
    { command = "git status", cwd = "/work/maps/" },
  }) do
    local kind, decision = decide(raw)
    MiniTest.expect.equality({ kind, decision }, { "command", "allow" })
  end
  for _, text in ipairs({ "git status; rm -rf x", "git status --short", "git", " git status" }) do
    local kind, decision = decide({ command = text })
    MiniTest.expect.equality({ kind, decision }, { "command", "deny" })
  end
  -- Another meaning is possible, so nothing is matched and the person is asked.
  for _, raw in ipairs({
    { command = "git status", cwd = "/work/other" },
    { command = "git status", cwd = false },
    { command = "git status", dangerouslyDisableSandbox = true },
    { command = "git status", path = "notes.txt" },
    { command = { "git status" } },
    { command = "  " },
    { command = 42 },
    {},
  }) do
    MiniTest.expect.equality((decide(raw)), "unknown")
  end
  MiniTest.expect.equality((decide({ command = "git status" }, { kind = "fetch" })), "unknown")
  MiniTest.expect.equality(Permission.gates.from_acp({ toolCall = { command = "git status" } }), { kind = "unknown" })
end

T["remembered"] = MiniTest.new_set()

local function permission_context(workspace)
  return {
    session_id = "session-1",
    agent = "codex",
    adapter = { command = "codex-acp", args = { "serve" } },
    workspace = workspace,
  }
end

T["remembered"]["applies workspace and field checks to every command kind"] = function()
  local root = nvim.fn.tempname()
  MiniTest.finally(function()
    nvim.fn.delete(root, "rf")
  end)
  local context = permission_context(root)
  local store = assert(Permission.store(root .. "/permissions.json"))
  local scoped = assert(Permission.auto_approve_scoped({ commands = { { "example" } } }))
  local function operation(kind, raw)
    return Permission.gates.from_acp({ toolCall = { kind = kind, rawInput = raw } }, root)
  end
  assert(store:remember(context, operation("execute", { command = "example" }), "allow", "always"))
  for _, kind in ipairs({ "execute", "command", "shell" }) do
    local same = operation(kind, { command = "example", cwd = root .. "/", timeout = 1000, description = "Example" })
    MiniTest.expect.equality(store:evaluate(context, same), "allow")
    MiniTest.expect.equality(Permission.gates.check(scoped, same), "allow")
    for _, extra in ipairs({
      { cwd = root .. "/other" },
      { cwd = false },
      { env = { FORMAT = "short" } },
      { dangerouslyDisableSandbox = true },
      { args = { "extra" } },
      { argv = { "example", "extra" } },
      { CommandLine = "another" },
    }) do
      local request = operation(kind, nvim.tbl_extend("force", { command = "example" }, extra))
      MiniTest.expect.equality(store:evaluate(context, request), "ask")
      MiniTest.expect.equality(Permission.gates.check(scoped, request), "deny")
      MiniTest.expect.equality(request.kind, "unknown")
      MiniTest.expect.equality(store:remember(context, request, "allow", "session"), nil)
    end
    local list = operation(kind, { argv = { "example", "one" }, cwd = root })
    MiniTest.expect.equality(Permission.gates.check(scoped, list), "allow")
    MiniTest.expect.equality(operation(kind, { argv = list.command, args = { "two" } }).kind, "unknown")
  end
end

T["remembered"]["keeps whole shell strings distinct from argument list prefixes after reload"] = function()
  local root = nvim.fn.tempname()
  MiniTest.finally(function()
    nvim.fn.delete(root, "rf")
  end)
  local context = permission_context(root)
  local path = root .. "/permissions.json"
  local store = assert(Permission.store(path))
  local function request(command)
    return Permission.gates.from_acp({ toolCall = { kind = "execute", rawInput = { command = command } } })
  end
  local text = request("example")
  local list = request({ "example" })
  local longer = request({ "example", "more" })
  assert(store:remember(context, text, "allow", "always"))
  MiniTest.expect.equality(store:evaluate(context, longer), "ask")
  MiniTest.expect.equality(store:evaluate(context, list), "ask")
  assert(store:remember(context, list, "deny", "always"))
  local reloaded = assert(Permission.store(path))
  MiniTest.expect.equality(reloaded:evaluate(context, text), "allow")
  MiniTest.expect.equality(reloaded:evaluate(context, request("example more")), "ask")
  MiniTest.expect.equality(reloaded:evaluate(context, longer), "deny")
  MiniTest.expect.equality(reloaded:evaluate(context, list), "deny")
end

T["remembered"]["requires a displayable command before matching or saving"] = function()
  local store = assert(Permission.store(nvim.fn.tempname()))
  local context = permission_context("/work")
  for _, argv in ipairs({ {}, { "  " }, { "example", "a\0b" } }) do
    local request = { kind = "command", command = argv }
    local decision, err = Permission.gates.check(Permission.ask_human(), request)
    MiniTest.expect.equality(decision, nil)
    MiniTest.expect.equality(err, "permission command must be a dense array of strings")
    local rule, rule_error = store:remember(context, request, "allow", "session")
    MiniTest.expect.equality(rule, nil)
    MiniTest.expect.equality(rule_error, "only valid file_edit and command requests can be remembered")
  end
  local policy, err = Permission.auto_approve_scoped({ commands = { {} } })
  MiniTest.expect.equality(policy, nil)
  MiniTest.expect.equality(err, "permission command scope must contain a program")
end

T["remembered"]["persists exact adapter and workspace command prefixes"] = function()
  local root = nvim.fn.tempname()
  local path = nvim.fs.joinpath(root, "permissions.json")
  local context = permission_context(nvim.fs.joinpath(root, "workspace"))
  local store = assert(Permission.store(path))

  local rule = assert(store:remember(context, { kind = "command", command = { "git", "status" } }, "allow", "always"))
  MiniTest.expect.equality(rule.lifetime, "always")

  local reloaded = assert(Permission.store(path))
  MiniTest.expect.equality(
    reloaded:evaluate(context, { kind = "command", command = { "git", "status", "--short" } }),
    "allow"
  )
  MiniTest.expect.equality(reloaded:evaluate(context, { kind = "command", command = { "git", "push" } }), "ask")
  local other_workspace = permission_context(nvim.fs.joinpath(root, "other"))
  MiniTest.expect.equality(
    reloaded:evaluate(other_workspace, { kind = "command", command = { "git", "status" } }),
    "ask"
  )
  local other_adapter = permission_context(context.workspace)
  other_adapter.adapter.args = { "other" }
  MiniTest.expect.equality(reloaded:evaluate(other_adapter, { kind = "command", command = { "git", "status" } }), "ask")
  nvim.fn.delete(root, "rf")
end

T["remembered"]["does not apply a rule remembered for one agent to a handoff target on another"] = function()
  local root = nvim.fn.tempname()
  local path = nvim.fs.joinpath(root, "permissions.json")
  local context = permission_context(nvim.fs.joinpath(root, "workspace"))
  local store = assert(Permission.store(path))

  assert(store:remember(context, { kind = "command", command = { "git", "status" } }, "allow", "always"))
  MiniTest.expect.equality(store:evaluate(context, { kind = "command", command = { "git", "status" } }), "allow")

  local other_agent = permission_context(context.workspace)
  other_agent.agent = "claude"
  MiniTest.expect.equality(store:evaluate(other_agent, { kind = "command", command = { "git", "status" } }), "ask")
  nvim.fn.delete(root, "rf")
end

T["remembered"]["does not match or remember command-less execution as a command grant"] = function()
  local root = nvim.fn.tempname()
  MiniTest.finally(function()
    nvim.fn.delete(root, "rf")
  end)
  local context = permission_context(root)
  local store = assert(Permission.store(nvim.fs.joinpath(root, "permissions.json")))
  assert(store:remember(context, { kind = "command", command = { "git" } }, "allow", "always"))
  local request = Permission.gates.from_acp({ toolCall = { kind = "execute" } })

  MiniTest.expect.equality(store:evaluate(context, request), "ask")
  for _, lifetime in ipairs({ "session", "always" }) do
    local rule, err = store:remember(context, request, "allow", lifetime)
    MiniTest.expect.equality(rule, nil)
    MiniTest.expect.equality(err, "only valid file_edit and command requests can be remembered")
  end
  MiniTest.expect.equality(#assert(store:list()), 1)
end

T["remembered"]["keeps session rules in memory and file rules scoped to one exact path"] = function()
  local root = nvim.fn.tempname()
  local path = nvim.fs.joinpath(root, "permissions.json")
  local workspace = nvim.fs.joinpath(root, "workspace")
  local context = permission_context(workspace)
  local store = assert(Permission.store(path))
  local exact_path = nvim.fs.joinpath(workspace, "lua", "init.lua")

  assert(store:remember(context, { kind = "file_edit", path = "lua/init.lua" }, "deny", "session"))
  MiniTest.expect.equality(store:evaluate(context, { kind = "file_edit", path = exact_path }), "deny")
  MiniTest.expect.equality(
    store:evaluate(context, { kind = "file_edit", path = nvim.fs.joinpath(workspace, "lua", "other.lua") }),
    "ask"
  )
  assert(store:clear_session("session-1"))
  MiniTest.expect.equality(store:evaluate(context, { kind = "file_edit", path = exact_path }), "ask")

  assert(store:remember(context, { kind = "file_edit", path = exact_path }, "allow", "always"))
  local reloaded = assert(Permission.store(path))
  MiniTest.expect.equality(reloaded:evaluate(context, { kind = "file_edit", path = exact_path }), "allow")
  nvim.fn.delete(root, "rf")
end

local function linked_workspace()
  local root = nvim.fn.tempname()
  MiniTest.finally(function()
    nvim.fn.delete(root, "rf")
  end)
  local project, other = root .. "/project", root .. "/other"
  assert(nvim.fn.mkdir(project .. "/src", "p") == 1)
  assert(nvim.fn.mkdir(other .. "/nested", "p") == 1)
  assert(nvim.fn.writefile({ "outside" }, other .. "/existing") == 0)
  assert(nvim.uv.fs_symlink(other .. "/nested", project .. "/deep"))
  assert(nvim.uv.fs_symlink(other, project .. "/notes"))
  assert(nvim.uv.fs_symlink(project .. "/src", project .. "/alias"))
  assert(nvim.uv.fs_symlink(other .. "/absent", project .. "/dangling"))
  assert(nvim.uv.fs_symlink("loop", project .. "/loop"))
  return project, other
end

T["policy"]["compares resolved directories for existing and future edits"] = function()
  local project, other = linked_workspace()
  local scoped = assert(Permission.auto_approve_scoped({ paths = { project } }))
  for _, name in ipairs({
    "notes/existing",
    "notes/new",
    "deep/../existing",
    "deep/../new/future",
    "missing/../file",
    "dangling",
    "dangling/file",
    "loop/file",
  }) do
    MiniTest.expect.equality(Permission.gates.file_edit(scoped, project .. "/" .. name), "deny")
  end
  local alias = assert(Permission.auto_approve_scoped({ paths = { project .. "/alias" } }))
  MiniTest.expect.equality(Permission.gates.file_edit(alias, project .. "/src/new/file"), "allow")
  MiniTest.expect.equality(Permission.gates.file_edit(alias, project .. "/src2/new"), "deny")
  local relative =
    Permission.gates.from_acp({ toolCall = { kind = "edit", rawInput = { path = "alias/new" } } }, project)
  MiniTest.expect.equality(Permission.gates.check(alias, relative), "allow")
  assert(nvim.uv.fs_unlink(project .. "/alias"))
  assert(nvim.uv.fs_symlink(other, project .. "/alias"))
  MiniTest.expect.equality(Permission.gates.check(alias, relative), "deny")
  local invalid, err = Permission.auto_approve_scoped({ paths = { project .. "/loop" } })
  MiniTest.expect.equality({ invalid, err }, { nil, "could not resolve permission path scope" })
end

T["remembered"]["matches the resolved file even before its creation"] = function()
  local project, other = linked_workspace()
  local context = permission_context(project)
  local path = project .. "/permissions.json"
  local store = assert(Permission.store(path))
  local function edit(name)
    return { kind = "file_edit", path = name }
  end
  assert(store:remember(context, edit("new"), "allow", "always"))
  MiniTest.expect.equality(store:evaluate(context, edit("deep/../new")), "ask")
  MiniTest.expect.equality(store:evaluate(context, edit("missing/../new")), "ask")
  local rule = assert(store:remember(context, edit("deep/../future"), "deny", "always"))
  MiniTest.expect.equality(rule.path, other .. "/future")
  assert(store:remember(context, edit("alias/file"), "allow", "always"))
  local reloaded = assert(Permission.store(path))
  MiniTest.expect.equality(reloaded:evaluate(context, edit("src/file")), "allow")
  assert(nvim.fn.writefile({ "text" }, project .. "/src/file") == 0)
  MiniTest.expect.equality(reloaded:evaluate(context, edit("alias/file")), "allow")
  MiniTest.expect.equality(reloaded:evaluate(context, edit("notes/future")), "deny")
  for _, name in ipairs({ "missing/../new", "dangling", "loop" }) do
    local saved, err = store:remember(context, edit(name), "allow", "session")
    MiniTest.expect.equality({ saved, err }, { nil, "could not resolve permission file path" })
  end
end

T["policy"]["compares the command directory after following links"] = function()
  local project = linked_workspace()
  local function command(cwd)
    return Permission.gates.from_acp({
      toolCall = { kind = "execute", rawInput = { command = "example", cwd = cwd } },
    }, project)
  end
  MiniTest.expect.equality(command(project .. "/deep/..").kind, "unknown")
  MiniTest.expect.equality(command(project .. "/missing/..").kind, "unknown")
  MiniTest.expect.equality(command(project .. "/alias/..").kind, "command")
  MiniTest.expect.equality(command("deep/..").kind, "unknown")
  MiniTest.expect.equality(command("alias/..").kind, "command")
end

T["policy"]["compares edit targets in the Session workspace"] = function()
  local root = linked_workspace()
  local name = "src/$HOME"
  local path = root .. "/" .. name
  local kinds = {}
  for _, tool in ipairs({
    { rawInput = { path = name }, locations = { { path = path } } },
    { rawInput = { path = name }, content = { { type = "diff", path = path, newText = "text" } } },
    { rawInput = { path = "./" .. name }, locations = { { path = name } } },
    { rawInput = { path = path, file_path = name, filePath = "alias/$HOME" } },
    { rawInput = { path = name }, locations = { { path = root .. "/other" } } },
    { rawInput = { path = name }, content = { { type = "diff", path = "notes/$HOME", newText = "text" } } },
  }) do
    tool.kind = "edit"
    kinds[#kinds + 1] = Permission.gates.from_acp({ toolCall = tool }, root).kind
  end
  MiniTest.expect.equality(kinds, { "file_edit", "file_edit", "file_edit", "file_edit", "unknown", "unknown" })
end

T["remembered"]["a multi-file request has no single-file scope"] = function()
  local root = nvim.fn.tempname()
  local context = permission_context(root)
  local store = assert(Permission.store(root .. "/permissions.json"))
  local scoped = assert(Permission.auto_approve_scoped({ paths = { root } }))
  local path = root .. "/one"
  local data = {
    toolCall = {
      kind = "edit",
      rawInput = { path = path },
      content = { { type = "diff", path = path, newText = "one" } },
    },
  }
  local single = Permission.gates.from_acp(data, root)
  assert(store:remember(context, single, "allow", "session"))
  MiniTest.expect.equality(store:evaluate(context, single), "allow")
  MiniTest.expect.equality(Permission.gates.check(scoped, single), "allow")
  table.insert(data.toolCall.content, { type = "diff", path = root .. "/two", newText = "two" })
  local multiple = Permission.gates.from_acp(data, root)
  MiniTest.expect.equality(store:evaluate(context, multiple), "ask")
  MiniTest.expect.equality(Permission.gates.check(scoped, multiple), "deny")
  MiniTest.expect.equality(multiple.kind, "unknown")
end

T["remembered"]["lists and revokes rules without exposing mutable state"] = function()
  local root = nvim.fn.tempname()
  local path = nvim.fs.joinpath(root, "permissions.json")
  local context = permission_context(root)
  local store = assert(Permission.store(path))
  local rule = assert(store:remember(context, { kind = "command", command = { "make", "test" } }, "allow", "always"))

  local rules = assert(store:list())
  rules[1].command[1] = "mutated"
  MiniTest.expect.equality(assert(store:list())[1].command, { "make", "test" })
  MiniTest.expect.equality(store:revoke(rule.id), true)
  MiniTest.expect.equality(assert(store:list()), {})
  MiniTest.expect.equality(store:revoke(rule.id), false)
  nvim.fn.delete(root, "rf")
end

T["remembered"]["fails closed without replacing malformed state"] = function()
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(root, "p") == 1)
  local path = nvim.fs.joinpath(root, "permissions.json")
  assert(nvim.fn.writefile({ "not json" }, path) == 0)
  local context = permission_context(root)
  local store = assert(Permission.store(path))

  local decision, read_error = store:evaluate(context, { kind = "command", command = { "git" } })
  local rule, write_error = store:remember(context, { kind = "command", command = { "git" } }, "allow", "always")

  MiniTest.expect.equality(decision, nil)
  MiniTest.expect.equality(read_error, "permission state is not valid JSON")
  MiniTest.expect.equality(rule, nil)
  MiniTest.expect.equality(write_error, "permission state is not valid JSON")
  MiniTest.expect.equality(nvim.fn.readfile(path), { "not json" })
  nvim.fn.delete(root, "rf")
end

T["remembered"]["uses exact ACP option kinds instead of labels"] = function()
  local data = {
    options = {
      { optionId = "once", name = "Always allow this", kind = "allow_once" },
      { optionId = "forever", name = "Continue", kind = "allow_always" },
      { optionId = "custom", name = "Allow forever", kind = "adapter_custom" },
    },
  }

  MiniTest.expect.equality(
    { Permission.gates.remembered_choice(data, { outcome = { outcome = "selected", optionId = "forever" } }) },
    { "allow", "always" }
  )
  MiniTest.expect.equality(
    Permission.gates.remembered_choice(data, { outcome = { outcome = "selected", optionId = "custom" } }),
    nil
  )
  MiniTest.expect.equality(Permission.gates.remembered_response(data, "allow"), {
    outcome = { outcome = "selected", optionId = "once" },
  })
  MiniTest.expect.equality(Permission.gates.remembered_response({ options = { "allow" } }, "allow"), nil)
end

T["remembered"]["a repeated ID never identifies a decision or lifetime"] = function()
  local gates = Permission.gates
  local allow = { optionId = "shared", kind = "allow_always" }
  local deny = { optionId = "shared", kind = "reject_once" }
  local selected = { outcome = { outcome = "selected", optionId = "shared" } }
  for _, options in ipairs({ { allow, deny }, { deny, allow } }) do
    local data = { options = options }
    local decision, lifetime, err = gates.remembered_choice(data, selected)
    MiniTest.expect.equality({ decision, lifetime }, {})
    MiniTest.expect.equality(err, "the Agent sent duplicate option IDs")
    MiniTest.expect.equality(gates.remembered_response(data, "deny"), nil)
    MiniTest.expect.equality(gates.decision_options(data, "deny"), {})
    MiniTest.expect.equality(gates.response(data, "allow"), nil)
    MiniTest.expect.equality(gates.response(data, "deny"), { outcome = { outcome = "cancelled" } })
  end
end

T["policy"]["automatic answers use only the exact once-only kind in either order"] = function()
  -- Antigravity 1.1.1 offered allow_always before allow_once and reject_once
  -- (louiselm-ubqr2, ~/.local/state/acp-llm-adapter/proxy/sessions/
  -- d04b77b3-6061-4a74-9f01-8a3f9ef67155/log.jsonl). IDs and other orders are synthetic.
  local always = { optionId = "a", kind = "allow_always" }
  local allow = { optionId = "b", kind = "allow_once" }
  local reject = { optionId = "c", kind = "reject_once" }
  local never = { optionId = "d", kind = "reject_always" }
  for _, options in ipairs({
    { always, allow, reject },
    { never, reject, always, allow },
    { allow, always, reject, never },
    { { optionId = "e", kind = "allow_session" }, allow, { optionId = "c", kind = "deny_once" } },
  }) do
    for decision, id in pairs({ allow = "b", deny = "c" }) do
      MiniTest.expect.equality(Permission.gates.response({ options = options }, decision), {
        outcome = { outcome = "selected", optionId = id },
      })
    end
  end
end

T["policy"]["names, IDs and unfamiliar kinds never decide automatic permission"] = function()
  for _, options in ipairs({
    { { optionId = "a", name = "Allow and do not ask again" }, { optionId = "b", name = "Reject" } },
    { { optionId = "a", name = "Don't allow" }, { optionId = "b", name = "Allow" } },
    { { optionId = "a", kind = "disallow" }, { optionId = "b", kind = "unknown" } },
    { "yes", "no", "allow_once", "reject_once" },
  }) do
    MiniTest.expect.equality(Permission.gates.response({ options = options }, "deny"), {
      outcome = { outcome = "cancelled" },
    })
    MiniTest.expect.equality(Permission.gates.response({ options = options }, "allow"), nil)
  end
end

return T
