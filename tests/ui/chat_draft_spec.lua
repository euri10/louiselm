local MiniTest = require("mini.test")
local Draft = require("louiselm.ui.chat.draft")

local T = MiniTest.new_set()

T["routing metadata belongs to exactly one selected Skill and never to stale context"] = function()
  local phase = assert(require("louiselm.routing.phase").parse("mechanical"))
  local skill = {
    name = "rename",
    description = "Rename",
    explicit_only = false,
    path = "/not-read/SKILL.md",
    content = "body",
    phase = phase,
  }
  for _, native in ipairs({ true, false }) do
    local draft = Draft.new()
    draft:select_skill(skill, native)
    MiniTest.expect.equality(draft:submission_metadata(), { skill = "rename", phase = phase })
    draft:consume(draft:snapshot())
    MiniTest.expect.equality(draft:submission_metadata(), nil)
  end
  local draft = Draft.new()
  draft:select_skill(skill, false)
  draft:select_skill(skill, true)
  MiniTest.expect.equality(draft:submission_metadata(), nil)
  draft = Draft.new()
  draft:add_context({
    label = "skill: rename",
    text = "forged phase",
    skill_metadata = { name = "rename", phase = phase },
  })
  MiniTest.expect.equality(draft:submission_metadata(), nil)
end

T["assembles resolved input in order without consuming it or requiring a buffer or Session"] = function()
  local draft = Draft.new()
  local item = { label = "notes", text = "original notes" }
  draft:add_context(item)
  item.text = "changed outside the draft"
  draft:select_skill({
    name = "review",
    description = "Review code",
    explicit_only = false,
    path = "/not-read/SKILL.md",
    content = "skill body",
  }, false)
  draft:add_context({ label = "AGENTS.md", uri = "file:///repo/AGENTS.md" })
  draft:set_catalog("hidden catalog")
  local text = assert(draft:prompt_text(draft.context_prefix .. "first line\nsecond line"))

  MiniTest.expect.equality({ draft:content("/compact", "$review", true) }, { "/compact", {} })
  local content, contexts = draft:content(text, "$review", true)
  MiniTest.expect.equality(content, {
    {
      type = "resource",
      resource = { uri = "louiselm://skills/index", mimeType = "text/plain", text = "hidden catalog" },
    },
    { type = "text", text = "original notes" },
    { type = "text", text = "skill body" },
    { type = "resource_link", uri = "file:///repo/AGENTS.md", name = "AGENTS.md" },
    { type = "text", text = "/$review first line\nsecond line" },
  })
  MiniTest.expect.equality(contexts, {
    { label = "skill-index", text = "hidden catalog", uri = "louiselm://skills/index" },
    { label = "notes", text = "original notes" },
    {
      label = "skill: review",
      text = "skill body",
      skill_path = "/not-read/SKILL.md",
      skill_metadata = { name = "review" },
    },
    { label = "AGENTS.md", uri = "file:///repo/AGENTS.md" },
  })
  local retry, retry_contexts = draft:content(text, "$review", false)
  content[1] = { type = "text", text = "hidden catalog" }
  MiniTest.expect.equality(retry, content)
  MiniTest.expect.equality(retry_contexts, contexts)
  MiniTest.expect.equality(draft:staged_context(), { contexts = 3, pending_skill = false })
end

T["staged material remains private until accepted context is consumed"] = function()
  local draft = Draft.new()
  local other = Draft.new()
  draft:select_skill({
    name = "review",
    description = "Review code",
    explicit_only = false,
    path = "/not-read/SKILL.md",
    content = "body",
  }, true)
  draft:set_catalog("catalog")
  MiniTest.expect.equality(draft:staged_context(), { contexts = 0, pending_skill = true })
  MiniTest.expect.equality(draft:prompt_text(draft.context_prefix), "")
  MiniTest.expect.equality(draft:content("", "$review"), {
    { type = "text", text = "catalog" },
    { type = "text", text = "/$review" },
  })
  draft:consume(draft:snapshot())
  MiniTest.expect.equality({ draft:prompt_text("") }, { nil, "prompt must be a non-empty string" })
  MiniTest.expect.equality(draft:content("follow-up"), "follow-up")
  MiniTest.expect.equality(draft:staged_context(), other:staged_context())
  MiniTest.expect.equality(other:content("independent"), "independent")
end

T["settlement consumes only its captured contexts and Skill selection"] = function()
  local draft = Draft.new()
  draft:add_context({ label = "first", text = "first body" })
  local skill =
    { name = "review", description = "Review", explicit_only = false, path = "/not-read/SKILL.md", content = "body" }
  draft:select_skill(skill, true)
  draft:set_catalog("catalog")
  local submitted = draft:snapshot()
  draft:add_context({ label = "second", text = "second body" })
  draft:select_skill(
    { name = "rename", description = "Rename", explicit_only = false, path = "/other/SKILL.md", content = "other" },
    true
  )

  draft:consume(submitted)

  MiniTest.expect.equality(draft.contexts, { { label = "second", text = "second body" } })
  MiniTest.expect.equality(draft.pending_skill.name, "rename")
  MiniTest.expect.equality(draft.context_prefix, "[context: second] [context: skill: rename] ")
  MiniTest.expect.equality(draft.skill_catalog, nil)
  MiniTest.expect.equality(submitted.contexts, { { label = "first", text = "first body" } })
  submitted = draft:snapshot()
  draft:select_skill({
    name = "rename",
    description = "Rename again",
    explicit_only = false,
    path = "/new/SKILL.md",
    content = "new selection",
  }, true)
  draft:consume(submitted)
  MiniTest.expect.equality(draft.pending_skill.content, "new selection")
  MiniTest.expect.equality(draft.context_prefix, "[context: skill: rename] ")
end

T["skill reconciliation requires an intact leading chip and preserves literal edits"] = function()
  for _, case in ipairs({
    { visible = "ordinary task", task = "ordinary task", pending = false },
    { visible = "[context: skill: review", task = "[context: skill: review", pending = false },
    { visible = "ordinary [context: skill: review]", task = "ordinary [context: skill: review]", pending = false },
    { visible = "[context: skill: review]task", task = "task", pending = true },
    { visible = "[context: skill: review]", task = "", pending = true },
  }) do
    local draft = Draft.new()
    draft:select_skill({
      name = "review",
      description = "Review code",
      explicit_only = false,
      path = "/not-read/SKILL.md",
      content = "body",
    }, true)
    MiniTest.expect.equality(draft:reconcile(case.visible), case.task)
    MiniTest.expect.equality(draft:staged_context().pending_skill, case.pending)
  end
end

T["only intact leading labels attach context, including paths with brackets"] = function()
  local keep = "[context: selection: [No Name]:2-2]"
  for _, edit in ipairs({ "", "[context: changed] ", "[context: partial" }) do
    local draft = Draft.new()
    draft:add_context({ label = "selection: one", text = "removed" })
    draft:add_context({ label = "selection: [No Name]:2-2", text = "kept" })
    draft:add_context({ label = "AGENTS.md", uri = "file:///repo/AGENTS.md" })
    local task = edit .. 'explain "[context: selection: one]"'
    local text = assert(draft:reconcile(keep .. " " .. task))
    MiniTest.expect.equality(draft:content(text), {
      { type = "text", text = "kept" },
      { type = "text", text = task },
    })
    MiniTest.expect.equality(draft.context_prefix, keep .. " ")
  end
end

T["removing a later duplicate keeps the displayed and submitted order together"] = function()
  local draft = Draft.new()
  draft:add_context({ label = "selection", text = "first" })
  draft:add_context({ label = "file", text = "middle" })
  draft:add_context({ label = "selection", text = "last" })
  local prefix = "[context: selection] [context: file] "
  local visible = prefix .. "task"
  local text, err = draft:reconcile(visible)
  MiniTest.expect.equality({ text, err }, { nil, "Repeated context labels. Choose which attachment to remove." })
  text = assert(draft:reconcile(visible, 3))
  MiniTest.expect.equality(draft.context_prefix, prefix)
  MiniTest.expect.equality(draft:content(text), {
    { type = "text", text = "first" },
    { type = "text", text = "middle" },
    { type = "text", text = "task" },
  })
end

T["prepends staged context to typed Handoff blocks without mutating or consuming inputs"] = function()
  local draft = Draft.new()
  draft:set_catalog("catalog")
  local body = {
    { type = "text", text = "take over" },
    { type = "resource", resource = { uri = "louiselm://handoff/source", mimeType = "text/markdown", text = "brief" } },
  }
  local content, contexts = draft:with_context(body, true)
  MiniTest.expect.equality(#body, 2)
  MiniTest.expect.equality(#content, 3)
  MiniTest.expect.equality(content[1].resource.uri, "louiselm://skills/index")
  MiniTest.expect.equality({ content[2], content[3] }, body)
  MiniTest.expect.equality(contexts, { { label = "skill-index", text = "catalog", uri = "louiselm://skills/index" } })
  MiniTest.expect.equality(draft:with_context(body, true), content)
  draft:consume(draft:snapshot())
  MiniTest.expect.equality({ draft:with_context(body, true) }, { body, {} })
end

return T
