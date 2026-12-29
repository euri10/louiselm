local MiniTest = require("mini.test")
local Status = require("louiselm.ui.chat.status")

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

local T = MiniTest.new_set()

local function snapshot(id, agent)
  return { id = id, name = id, agent = agent, status = "ready", current_turn = 0, config_options = {} }
end

T["a reset never offers Continue for uncertain work"] = function()
  local state = snapshot("session", "agent")
  state.session_failure = { id = "limit", revision = 1, severity = "error", title = "Limit", resets_at = os.time() }
  state.queue_blocker = "uncertain"
  MiniTest.expect.equality(Status.turn_label(state), "Usage limit reset · Review :LouiselmQueue")
end

T["winbar counts completed compactions beside context with neutral styling"] = function()
  local state = snapshot("session", "agent")
  state.source = "loaded"
  state.context = { used = 24, size = 100, percentage = 24, stale = false }
  state.compactions = {
    { id = "replayed", status = "completed" },
    { id = "live", status = "completed", summary = {} },
    { id = "active", status = "in_progress" },
    { id = "failed", status = "failed" },
    { id = "cancelled", status = "cancelled" },
    { id = "unknown", status = "_paused" },
  }
  local before = nvim.deepcopy(state)
  local bar = Status.session_winbar(state)
  MiniTest.expect.equality(
    nvim.api.nvim_eval_statusline(bar, { use_winbar = true, maxwidth = 200 }).str,
    "Your turn · agent · ctx 24% · compact ×2"
  )
  MiniTest.expect.equality(bar:find("%#LouiselmDerivedValue#compact ×2%*", 1, true) ~= nil, true)
  MiniTest.expect.equality(state, before)
end

T["winbar hides unobserved completions and elides the count with optional telemetry"] = function()
  local state = snapshot("session", "agent")
  local function rendered(width)
    local bar = Status.session_winbar(state, nil, width)
    return nvim.api.nvim_eval_statusline(bar, { use_winbar = true, maxwidth = 200 }).str
  end
  MiniTest.expect.equality(rendered(), "Your turn · agent")
  for _, entities in ipairs({ {}, { { id = "c", status = "in_progress" } }, { { id = "c", status = "failed" } } }) do
    state.compactions = entities
    MiniTest.expect.equality(rendered(), "Your turn · agent")
  end
  state.context = { used = 3, size = 100, percentage = 3, stale = false }
  MiniTest.expect.equality(rendered(), "Your turn · agent · ctx 3%")
  state.context = nil
  state.compactions = { { id = "c", status = "completed" } }
  local wide = "Your turn · agent · compact ×1"
  MiniTest.expect.equality(rendered(), wide)
  MiniTest.expect.equality(rendered(nvim.fn.strdisplaywidth(wide) - 1), "Your turn · agent")
  MiniTest.expect.equality(rendered(200), wide)
end

T["header shows routing authority beside the confirmed pair"] = function()
  local state = snapshot("session", "agent")
  state.auto_mode = "manual"
  state.config_options = {
    { id = "model", name = "Model", type = "select", current_value = "large" },
    { id = "effort", name = "Effort", type = "select", current_value = "high" },
  }
  local lines = Status.session_header(state)
  MiniTest.expect.equality(lines[2]:find("routing=Pinned", 1, true) ~= nil, true)
  MiniTest.expect.equality(lines[3], "ACP options: Model=large · Effort=high")
  state.auto_mode = "auto"
  MiniTest.expect.equality(Status.session_header(state)[2]:find("routing=Auto", 1, true) ~= nil, true)
  state.routing_recovery = { turn_id = "failed-turn", reason = "turn_failed" }
  MiniTest.expect.equality(Status.session_header(state)[2]:find("recovery=baseline", 1, true) ~= nil, true)
  state.auto_mode = "manual"
  MiniTest.expect.equality(Status.session_header(state)[2]:find("recovery=pinned", 1, true) ~= nil, true)
end

T["routing shows the decision separately from the grant and confirmed Model"] = function()
  local state = snapshot("session", "agent")
  state.auto_mode = "auto"
  state.config_options =
    { { id = "model", name = "Model", category = "model", current_value = "large", type = "select" } }
  local function shows(text)
    local before = nvim.deepcopy(state)
    local lines = Status.session_header(state)
    assert(lines[2]:find(text, 1, true), lines[2])
    MiniTest.expect.equality(lines[3], "ACP options: Model=large")
    MiniTest.expect.equality(state, before)
  end
  shows("Rules only · classifier off")
  state.classifier = { provider = "Other", model = "tiny", recent_turns = 1, input_bytes = 2048, classifying = true }
  shows("Classifying")
  assert(Status.session_winbar(state):find("Classifying", 1, true))
  state.classifier.classifying = false
  state.auto_mode = "manual"
  shows("Classifier bypassed by pin")
  state.auto_mode = "auto"
  local selection = { reason = "qualified", rule = "implementation", requested = { model = "small", effort = "low" } }
  state.routing_decision = { selection = selection }
  shows("Rules · implementation · main request small / low")
  local receipt = {
    outcome = "selected",
    elapsed_ms = 87,
    disclosure = { provider = "Other", model = "tiny", input_bytes = 412, recent_turns = 1 },
  }
  selection.classifier = receipt
  shows("Classified · implementation · main request small / low")
  shows("Dispatched to Other · helper tiny · 412 B · 1 recent exchange")
  shows("Include helper charges in task cost · cancellation may still be billed")
  shows("Classifier overhead · 87 ms · tokens unknown · cost unknown")
  state.classifier.usage = { tokens = { total_tokens = { total = 0 } }, costs = { { total = 0.01, currency = "USD" } } }
  shows("87 ms · 0 tokens · 0.01 USD")
  state.classifier.usage = nil
  selection.reason, selection.rule, selection.requested = "baseline", nil, { model = "large" }
  for code, label in pairs({
    deadline = "timeout",
    uncertain = "uncertain",
    invalid_answer = "invalid answer",
    no_candidate = "no eligible candidate",
    unsupported_runtime = "unsupported runtime",
  }) do
    receipt.outcome = code
    shows("Baseline · classifier " .. label .. " · main request large")
  end
  receipt.outcome = "cancelled"
  shows("Classifier cancelled")
  receipt.disclosure = nil
  shows("No recorded dispatch")
end

T["Agent hover span uses display columns and disappears when compacted"] = function()
  local state = snapshot("session-1", "codex")
  state.name = "界 100%"
  local bar, _, _, span = Status.session_winbar(state, nil, 200)
  local rendered = nvim.api.nvim_eval_statusline(bar, { maxwidth = 200 }).str
  local start = assert(rendered:find("codex", 1, true))
  local column = nvim.fn.strdisplaywidth(rendered:sub(1, start - 1)) + 1
  MiniTest.expect.equality(span, { first = column, last = column + 4 })
  local _, _, _, narrow = Status.session_winbar(state, nil, 10)
  MiniTest.expect.equality(narrow, nil)
end

T["compact options count hidden controls and restore after resize"] = function()
  local state = snapshot("session-1", "codex")
  state.name = "Review"
  state.config_options = {
    { id = "m", name = "Model", category = "model", type = "select", current_value = "GPT-6" },
    { id = "e", name = "Effort", category = "thought_level", type = "select", current_value = "high" },
    { id = "fast", name = "Fast", type = "boolean", current_value = false },
  }
  local function rendered(width)
    local bar = Status.session_winbar(state, nil, width)
    return nvim.api.nvim_eval_statusline(bar, { use_winbar = true, maxwidth = 200 }).str
  end
  MiniTest.expect.equality(rendered(200), "Your turn · Review · codex · GPT-6 e=high +1")
  MiniTest.expect.equality(rendered(37), "Your turn · Review · codex · GPT-6 +2")
  MiniTest.expect.equality(rendered(35), "Your turn · Review · codex · opts")
  state.source = "loaded"
  MiniTest.expect.equality(rendered(200), "Your turn · Review · codex · GPT-6 e=high +1")
end

T["options and limits targets never collide with background Sessions"] = function()
  local state = snapshot("current", "codex")
  state.config_options = { { id = "fast", name = "Fast", type = "boolean", current_value = false } }
  local backgrounds = {}
  for index = 1, 100 do
    backgrounds[index] = snapshot("background-" .. index, "codex")
  end
  local base, agent, visible = Status.session_winbar(state, { text = "limits", group = "Normal" }, 200)
  local _, targets = Status.layout_winbar(base, agent, backgrounds, 10000, visible and state.id or nil)
  MiniTest.expect.equality(targets[98], { session = "current" })
  MiniTest.expect.equality(targets[99], { agent = "codex" })
  MiniTest.expect.equality(targets[100], "background-97")
  MiniTest.expect.equality(targets[101], "background-98")
  MiniTest.expect.equality(targets[103], "background-100")
end

T["whole-line budget preserves urgent attention before optional details"] = function()
  local state = snapshot("current", "codex")
  state.name = "Review"
  state.config_options = {
    { id = "model", name = "Model", category = "model", type = "select", current_value = "界 100% long-model" },
  }
  local urgent = snapshot("urgent", "claude")
  urgent.status = "waiting_permission"
  local backgrounds = { urgent }
  local width = 30
  local base, agent, visible = Status.session_winbar(state, nil, width - Status.background_width(backgrounds))
  local used = nvim.api.nvim_eval_statusline(base, { maxwidth = 200 }).width
  local bar, targets = Status.layout_winbar(base, agent, backgrounds, width - used, visible and state.id or nil)
  local rendered = nvim.api.nvim_eval_statusline(bar, { use_winbar = true, maxwidth = width }).str
  MiniTest.expect.equality(rendered:find("Your turn", 1, true) ~= nil, true)
  MiniTest.expect.equality(rendered:find("! urgent", 1, true) ~= nil, true)
  MiniTest.expect.equality(targets[98], { session = "current" })
  local wide = Status.session_winbar(state, nil, 200)
  MiniTest.expect.equality(
    nvim.api.nvim_eval_statusline(wide, { maxwidth = 200 }).str,
    "Your turn · Review · codex · 界 100% long-model"
  )
end

T["renders header highlights and escaped winbars without changing snapshots"] = function()
  local state = snapshot("session-1", "codex")
  state.name = "界\n100%"
  state.acp_session_id = "acp-1"
  state.config_options = {
    {
      id = "model",
      name = "Model",
      type = "select",
      current_value = "astra",
      options = { { value = "astra", name = "GPT-6" } },
    },
    { id = "fast", name = "Fast", type = "boolean", current_value = false },
  }
  state.context = { used = 25, size = 100, percentage = 25, stale = true }
  state.cost = { amount = 0.5, currency = "USD" }
  local before = nvim.deepcopy(state)
  local lines, highlights = Status.session_header(state)
  MiniTest.expect.equality(lines, {
    "# codex/acp-1 · 界 100% · session-1",
    "Session: status=ready · display=Your turn",
    "ACP options: Model=GPT-6 · Fast=false",
    "Telemetry: context=25/100 (25% stale) · cost=0.5 USD",
  })
  local values = {}
  for _, highlight in ipairs(highlights) do
    values[#values + 1] = {
      lines[highlight.line + 1]:sub(highlight.start_col + 1, highlight.end_col),
      highlight.group,
    }
  end
  MiniTest.expect.equality(values, {
    { "display=Your turn", "LouiselmStatusReady" },
    { "Model=GPT-6", "LouiselmAcpValue" },
    { "Fast=false", "LouiselmAcpValue" },
    { "context=25/100", "LouiselmAcpValue" },
    { "25% stale", "LouiselmDerivedValue" },
    { "cost=0.5 USD", "LouiselmAcpValue" },
  })
  local base, agent = Status.session_winbar(state)
  MiniTest.expect.equality(agent, nil)
  MiniTest.expect.equality(
    nvim.api.nvim_eval_statusline(base, { use_winbar = true, maxwidth = 200 }).str,
    "Your turn · 界 100% · codex · opts · ctx 25% stale · cost=0.5 USD"
  )
  MiniTest.expect.equality(state, before)
end

T["returns independent width-specific click targets and keeps urgent entries pinned"] = function()
  local current = snapshot("current", "codex")
  local backgrounds = {
    snapshot("界界", "codex"),
    snapshot("unseen", "claude"),
    snapshot("urgent", "claude"),
  }
  backgrounds[2].unread_turn_id = string.rep("a", 32)
  backgrounds[3].status = "waiting_permission"
  local before = nvim.deepcopy(backgrounds)
  local limits = { text = "limits 20%/5h", group = "LouiselmStatusWarning" }
  local base, agent = Status.session_winbar(current, limits)
  local wide, wide_targets = Status.layout_winbar(base, agent, backgrounds, 100)
  local narrow, narrow_targets = Status.layout_winbar(base, agent, backgrounds, 0)
  MiniTest.expect.equality(wide_targets, { "界界", "unseen", "urgent", [99] = { agent = "codex" } })
  MiniTest.expect.equality(narrow_targets, { false, false, "urgent", [99] = { agent = "codex" } })
  MiniTest.expect.equality(wide:find("● 界界", 1, true) ~= nil, true)
  MiniTest.expect.equality(narrow:find("%#LouiselmStatusReady#+1●", 1, true) ~= nil, true)
  MiniTest.expect.equality(narrow:find("%#LouiselmStatusWarning#+1●", 1, true) ~= nil, true)
  MiniTest.expect.equality(
    narrow:find("%3@v:lua.__louiselm_winbar_click@%#LouiselmStatusWarning#! urgent", 1, true) ~= nil,
    true
  )
  MiniTest.expect.equality(narrow:find("limits 20%%/5h", 1, true) ~= nil, true)
  local plain, empty_targets = Status.layout_winbar(base, nil, {}, 0)
  MiniTest.expect.equality(plain, base)
  MiniTest.expect.equality(empty_targets, {})
  MiniTest.expect.equality(backgrounds, before)
  MiniTest.expect.equality(limits, { text = "limits 20%/5h", group = "LouiselmStatusWarning" })
end

T["measures Unicode entries in display columns at the exact overflow boundary"] = function()
  local backgrounds = { snapshot("界界", "codex") }
  local _, fits = Status.layout_winbar("", nil, backgrounds, 6)
  local _, overflow = Status.layout_winbar("", nil, backgrounds, 5)
  MiniTest.expect.equality(fits, { "界界" })
  MiniTest.expect.equality(overflow, { false })
end

T["aligns corresponding options advertised with different Agent ids"] = function()
  local claude = snapshot("session-1", "claude")
  local codex = snapshot("session-2", "codex")
  -- Observed configOptions ids/names/categories, 2026-09-09; display values
  -- simplified below. This fixture describes no event ordering.
  -- ~/.local/state/acp-llm-adapter/proxy/sessions/<ACP-id>/log.jsonl
  -- claude/3282c3df-a569-4d46-9b35-358157805c69
  -- codex/01a083f4-469e-7351-97fb-205f6aa39a6f
  claude.config_options = {
    { id = "effort", name = "Effort", category = "thought_level", type = "select", current_value = "Xhigh" },
    { id = "fast", name = "Fast mode", category = "model_config", type = "select", current_value = "Off" },
  }
  codex.config_options = {
    {
      id = "collaboration_mode",
      name = "Collaboration mode",
      category = "collaboration_mode",
      type = "select",
      current_value = "Default",
    },
    {
      id = "reasoning_effort",
      name = "Reasoning effort",
      category = "thought_level",
      type = "select",
      current_value = "Xhigh",
    },
    { id = "fast-mode", name = "Fast mode", category = "model_config", type = "select", current_value = "Off" },
    -- Synthetic guard: model_config is a group, not one interchangeable control.
    { id = "temperature", name = "Temperature", category = "model_config", type = "select", current_value = "Low" },
  }
  local original_options = nvim.deepcopy({ claude.config_options, codex.config_options })
  local rows = Status.session_labels({ claude, codex })
  local function cells(row)
    return nvim.tbl_map(nvim.trim, nvim.split(row, " · ", { plain = true }))
  end
  MiniTest.expect.equality(cells(rows[1]), {
    "session-1",
    "Your turn",
    "claude",
    "Effort=Xhigh",
    "Fast mode=Off",
    "",
    "",
  })
  MiniTest.expect.equality(cells(rows[2]), {
    "session-2",
    "Your turn",
    "codex",
    "Reasoning effort=Xhigh",
    "Fast mode=Off",
    "Collaboration mode=Default",
    "Temperature=Low",
  })
  local first_fast = assert(rows[1]:find("Fast mode=Off", 1, true))
  local second_fast = assert(rows[2]:find("Fast mode=Off", 1, true))
  MiniTest.expect.equality(
    nvim.fn.strdisplaywidth(rows[1]:sub(1, first_fast - 1)),
    nvim.fn.strdisplaywidth(rows[2]:sub(1, second_fast - 1))
  )
  MiniTest.expect.equality({ claude.config_options, codex.config_options }, original_options)

  -- Synthetic ambiguity: two thought-level controls must not overwrite one another.
  codex.config_options[#codex.config_options + 1] = {
    id = "budget",
    name = "Thinking budget",
    category = "thought_level",
    type = "select",
    current_value = "Large",
  }
  rows = Status.session_labels({ claude, codex })
  MiniTest.expect.equality(rows[2]:find("Reasoning effort=Xhigh", 1, true) ~= nil, true)
  MiniTest.expect.equality(rows[2]:find("Thinking budget=Large", 1, true) ~= nil, true)
  MiniTest.expect.equality(rows[1]:find("Effort=Xhigh", 1, true) ~= nil, true)
end

T["colors the picker status cell with the winbar group for the same Session"] = function()
  local idle = snapshot("idle", "claude")
  local unseen = snapshot("unseen", "codex")
  local working = snapshot("working", "claude")
  working.status = "prompting"
  local failed = snapshot("failed", "claude")
  failed.status = "error"
  local states = { idle, unseen, working, failed }
  unseen.unread_turn_id = string.rep("a", 32)
  local labels, chunks = Status.session_labels(states)
  local groups = {}
  for index, row in ipairs(chunks) do
    local text = ""
    for _, chunk in ipairs(row) do
      text = text .. chunk[1]
      if chunk[2] ~= nil then
        groups[index] = { nvim.trim(chunk[1]), chunk[2] }
      end
    end
    -- Chunks redraw exactly the plain label, so filtering and display agree.
    MiniTest.expect.equality(text, labels[index])
  end
  MiniTest.expect.equality(groups, {
    { "Your turn", "LouiselmStatusReady" },
    { "Unread answer", "LouiselmStatusWarning" },
    { "Model responding", "LouiselmStatusActive" },
    { "Error", "LouiselmStatusError" },
  })

  unseen.unread_turn_id = nil
  local _, plain = Status.session_labels({ unseen })
  MiniTest.expect.equality(plain[1][2], { "Your turn", "LouiselmStatusReady" })
end

T["reported errors outrank unread and remain pinned, warnings are never red"] = function()
  local state = snapshot("peer", "mock")
  state.unread_turn_id = string.rep("a", 32)
  local title = "Capacity 100% %{1+1}"
  state.session_failure = { id = "test", revision = 1, title = title, severity = "error" }
  for _, severity in ipairs({ "error", "warning" }) do
    state.session_failure.severity = severity
    local group = severity == "error" and "LouiselmStatusError" or "LouiselmStatusWarning"
    local _, chunks = Status.session_labels({ state })
    MiniTest.expect.equality(chunks[1][2], { title, group })
    local bar = Status.session_winbar(state)
    assert(bar:find(group, 1, true))
    assert(nvim.api.nvim_eval_statusline(bar, { maxwidth = 200 }).str:find(title, 1, true))
    local background, targets = Status.layout_winbar("", nil, { state }, 0)
    assert(background:find(group, 1, true))
    if severity == "error" then
      MiniTest.expect.equality(targets[1], state.id)
      assert(nvim.api.nvim_eval_statusline(background, { maxwidth = 200 }).str:find(title, 1, true))
    end
  end
end

return T
