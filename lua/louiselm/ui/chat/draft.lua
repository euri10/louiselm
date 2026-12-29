---@class louiselm.ui.ChatDraft
---@field contexts louiselm.ui.ContextItem[] Ordered context snapshots; callers may read, but only draft operations mutate them.
---@field context_prefix string Visible context markers, independent of buffer coordinates.
---@field skill_catalog? string Hidden catalog pending for the first accepted model prompt.
---@field pending_skill? louiselm.skills.Skill Selected native skill, resolved only at submission.
---@field add_context fun(self: louiselm.ui.ChatDraft, item: louiselm.ui.ContextItem)
---@field select_skill fun(self: louiselm.ui.ChatDraft, skill: louiselm.skills.Skill, native: boolean): string?
---@field submission_metadata fun(self: louiselm.ui.ChatDraft): louiselm.routing.SubmissionMetadata? Explicit metadata for exactly one staged Skill.
---@field set_catalog fun(self: louiselm.ui.ChatDraft, catalog: string)
---@field cache_native_content fun(self: louiselm.ui.ChatDraft, content: string)
---@field cache_context_content fun(self: louiselm.ui.ChatDraft, index: integer, content: string)
---@field prompt_text fun(self: louiselm.ui.ChatDraft, text: unknown, reconciled?: boolean): string?, string?
---@field reconcile fun(self: louiselm.ui.ChatDraft, text: string, remove?: integer): string?, string?
---@field context_content fun(self: louiselm.ui.ChatDraft, embedded_context?: boolean): table[], louiselm.ui.ContextItem[]
---@field with_context fun(self: louiselm.ui.ChatDraft, content: string|table[], embedded_context?: boolean): string|table[], louiselm.ui.ContextItem[]
---@field content fun(self: louiselm.ui.ChatDraft, text: string, command_name?: string, embedded_context?: boolean): string|table[], louiselm.ui.ContextItem[]
---@field snapshot fun(self: louiselm.ui.ChatDraft): louiselm.ui.ChatDraft
---@field consume fun(self: louiselm.ui.ChatDraft, submitted: louiselm.ui.ChatDraft)
---@field staged_context fun(self: louiselm.ui.ChatDraft): louiselm.ui.StagedContext

---@class louiselm.ui.StagedContext
---@field contexts integer Number of queued context items.
---@field pending_skill boolean Whether a native-mode skill selection is pending.

local M = {}
local Draft = {}
Draft.__index = Draft

---Construct empty staged content for one Chat view; performs no I/O.
---@return louiselm.ui.ChatDraft draft
function M.new()
  return setmetatable({ contexts = {}, context_prefix = "" }, Draft)
end

---@param self louiselm.ui.ChatDraft
---@param label string
local function add_chip(self, label)
  self.context_prefix = self.context_prefix .. "[context: " .. label .. "] "
end

---@param label string
---@return string
local function chip(label)
  return "[context: " .. label .. "]"
end

---@param self louiselm.ui.ChatDraft
---@param label string
local function remove_chip(self, label)
  local first, last = self.context_prefix:find(chip(label) .. " ", 1, true)
  if first ~= nil then
    self.context_prefix = self.context_prefix:sub(1, first - 1) .. self.context_prefix:sub(last + 1)
  end
end

---Snapshot one validated context and append its presentation marker.
---@param self louiselm.ui.ChatDraft
---@param item louiselm.ui.ContextItem Validated at the Chat input boundary.
function Draft:add_context(item)
  self.contexts[#self.contexts + 1] = { label = item.label, text = item.text, uri = item.uri }
  add_chip(self, item.label)
end

---Stage a selected skill or its injected body; retain unread bodies for retry.
---Takes ownership of the selection built by the picker boundary.
---@param self louiselm.ui.ChatDraft
---@param skill louiselm.skills.Skill
---@param native boolean Whether invocation uses an advertised native command.
---@return string? error_message A missing injected body is staged but needs a read before submission.
function Draft:select_skill(skill, native)
  local label = "skill: " .. skill.name
  if native and self.pending_skill ~= nil then
    remove_chip(self, "skill: " .. self.pending_skill.name)
  end
  add_chip(self, label)
  if native then
    self.pending_skill = skill
  else
    self.contexts[#self.contexts + 1] = {
      label = label,
      text = skill.content,
      skill_path = skill.path,
      skill_metadata = { name = skill.name, phase = skill.phase },
    }
    if skill.content == nil then
      return "could not read selected skill: " .. skill.path
    end
  end
  return nil
end

---Resolve explicit selection metadata; multiple Skills or cleared context is uncertain.
---Pure: it reads neither Skill bytes nor prompt prose, and preserves the draft.
---@param self louiselm.ui.ChatDraft
---@return louiselm.routing.SubmissionMetadata? metadata Nil when no single workload is declared.
function Draft:submission_metadata()
  local selected = self.pending_skill and { name = self.pending_skill.name, phase = self.pending_skill.phase }
  for _, item in ipairs(self.contexts) do
    if item.skill_metadata ~= nil then
      if selected ~= nil then
        return nil
      end
      selected = item.skill_metadata
    end
  end
  return selected and { skill = selected.name, phase = selected.phase } or nil
end

---Hold the hidden catalog for a newly created inject Session.
---@param self louiselm.ui.ChatDraft
---@param catalog string Validated non-empty catalog.
function Draft:set_catalog(catalog)
  self.skill_catalog = catalog
end

---Retain a successful boundary read for the pending native selection, including across failed sends.
---@param self louiselm.ui.ChatDraft
---@param content string Resolved skill body.
function Draft:cache_native_content(content)
  self.pending_skill.content = content
end

---Retain a successful boundary read for an injected selection, including across failed sends.
---@param self louiselm.ui.ChatDraft
---@param index integer Existing context index.
---@param content string Resolved skill body.
function Draft:cache_context_content(index, content)
  self.contexts[index].text = content
end

---Keep only intact leading chips. Edited chips and quoted labels are user text.
---Removing a specific item can resolve a partial set of identical labels.
---@param self louiselm.ui.ChatDraft
---@param text string Current visible prompt without chevrons, never an explicit submit override.
---@param remove? integer Attachment chosen for removal, counting the native skill last.
---@return string? text User text without the recognized prefix, or nil until the selection is clear.
---@return string? error_message A label cannot identify which items to keep.
function Draft:reconcile(text, remove)
  if self.context_prefix ~= "" and text:sub(1, #self.context_prefix) == self.context_prefix then
    return text:sub(#self.context_prefix + 1)
  end
  local known, present, literal = {}, {}, {}
  for _, item in ipairs(self.contexts) do
    local marker = chip(item.label)
    known[marker] = (known[marker] or 0) + 1
  end
  if self.pending_skill ~= nil then
    local marker = chip("skill: " .. self.pending_skill.name)
    known[marker] = (known[marker] or 0) + 1
  end
  while text:sub(1, 10) == "[context: " do
    local marker
    for candidate in pairs(known) do
      if text:sub(1, #candidate) == candidate and (marker == nil or #candidate > #marker) then
        marker = candidate
      end
    end
    marker = marker or text:match("^%[context: [^\n]-%]")
    if marker == nil then
      break
    end
    text = text:sub(#marker + 1)
    local space = text:match("^ *")
    text = text:sub(#space + 1)
    if (present[marker] or 0) < (known[marker] or 0) then
      present[marker] = (present[marker] or 0) + 1
    else
      literal[#literal + 1] = marker .. space
    end
  end
  -- Rebuild in send order. Removing the first matching substring would move
  -- an intervening item when the user chose the later of two equal labels.
  self.context_prefix = ""
  local function keep(index, label)
    local marker = chip(label)
    if index == remove then
      known[marker] = known[marker] - 1
    elseif present[marker] then
      add_chip(self, label)
      return true
    end
    return false
  end
  local contexts = {}
  for index, item in ipairs(self.contexts) do
    if keep(index, item.label) then
      contexts[#contexts + 1] = item
    end
  end
  if self.pending_skill ~= nil and not keep(#self.contexts + 1, "skill: " .. self.pending_skill.name) then
    self.pending_skill = nil
  end
  self.contexts = contexts
  for marker, count in pairs(present) do
    if count < known[marker] then
      return nil, "Repeated context labels. Choose which attachment to remove."
    end
  end
  return table.concat(literal) .. text
end

---Remove the staged prefix from visible input and validate that something can be submitted.
---@param self louiselm.ui.ChatDraft
---@param text unknown Buffer text or an explicit Chat submit argument.
---@param reconciled? boolean Buffer input whose leading chips have already been removed.
---@return string? text User-authored text without the prefix.
---@return string? error_message Invalid or empty input without a staged context or skill.
function Draft:prompt_text(text, reconciled)
  if type(text) ~= "string" then
    return nil, "prompt must be a non-empty string"
  end
  local prefix = self.context_prefix
  if not reconciled and prefix ~= "" and text:sub(1, #prefix) == prefix then
    text = text:sub(#prefix + 1)
  end
  if text == "" and #self.contexts == 0 and self.pending_skill == nil then
    return nil, "prompt must be a non-empty string"
  end
  return text
end

---@param item louiselm.ui.ContextItem
---@return table block
local function context_block(item)
  if item.uri ~= nil then
    return { type = "resource_link", uri = item.uri, name = item.label }
  end
  return { type = "text", text = item.text }
end

---Assemble resolved contexts in transport order without I/O or state changes.
---@param self louiselm.ui.ChatDraft
---@param embedded_context? boolean Current Session capability.
---@return table[] content Fresh transport blocks.
---@return louiselm.ui.ContextItem[] contexts Exact attached contexts in transport order; entries are read-only.
function Draft:context_content(embedded_context)
  local content, contexts = {}, {}
  if self.skill_catalog ~= nil then
    local catalog = { label = "skill-index", text = self.skill_catalog, uri = "louiselm://skills/index" }
    contexts[#contexts + 1] = catalog
    if embedded_context then
      content[#content + 1] = {
        type = "resource",
        resource = { uri = catalog.uri, mimeType = "text/plain", text = self.skill_catalog },
      }
    else
      content[#content + 1] = { type = "text", text = self.skill_catalog }
    end
  end
  for _, item in ipairs(self.contexts) do
    contexts[#contexts + 1] = item
    content[#content + 1] = context_block(item)
  end
  return content, contexts
end

---Prepend resolved staged context to text or typed blocks without consuming it.
---@param self louiselm.ui.ChatDraft
---@param body string|table[] Caller-owned prompt content; not mutated.
---@param embedded_context? boolean Current Session capability.
---@return string|table[] content
---@return louiselm.ui.ContextItem[] contexts Exact contexts in transport order.
function Draft:with_context(body, embedded_context)
  local content, contexts = self:context_content(embedded_context)
  if #content == 0 then
    return body, contexts
  end
  if type(body) == "string" then
    if body ~= "" then
      content[#content + 1] = { type = "text", text = body }
    end
  else
    for _, block in ipairs(body) do
      content[#content + 1] = block
    end
  end
  return content, contexts
end

---Assemble a prompt from resolved inputs without consuming staged content.
---The caller reads missing skill bodies and resolves the native command against
---the current Session immediately before calling this pure transformation.
---@param self louiselm.ui.ChatDraft
---@param text string Validated user-authored text.
---@param command_name? string Resolved native command for this submission.
---@param embedded_context? boolean Current Session capability.
---@return string|table[] content Slash commands bypass all staged content.
---@return louiselm.ui.ContextItem[] contexts Exact attached contexts in transport order.
function Draft:content(text, command_name, embedded_context)
  if text:sub(1, 1) == "/" then
    return text, {}
  end
  local final_text = text
  if command_name ~= nil then
    final_text = text == "" and ("/" .. command_name) or ("/" .. command_name .. " " .. text)
  end
  return self:with_context(final_text, embedded_context)
end

---Capture staged ownership without consuming it or copying immutable context entries.
---@param self louiselm.ui.ChatDraft
---@return louiselm.ui.ChatDraft submitted Read-only selection for one pending input.
function Draft:snapshot()
  local submitted = M.new()
  for index, item in ipairs(self.contexts) do
    submitted.contexts[index] = item
  end
  submitted.pending_skill = self.pending_skill
  submitted.skill_catalog = self.skill_catalog
  submitted.context_prefix = self.context_prefix
  return submitted
end

---Consume an accepted input's captured selection while retaining later additions.
---@param self louiselm.ui.ChatDraft
---@param submitted louiselm.ui.ChatDraft Snapshot taken after resolving context bodies.
function Draft:consume(submitted)
  for _, accepted in ipairs(submitted.contexts) do
    for index, item in ipairs(self.contexts) do
      if item == accepted then
        remove_chip(self, item.label)
        table.remove(self.contexts, index)
        break
      end
    end
  end
  if submitted.pending_skill ~= nil and self.pending_skill == submitted.pending_skill then
    remove_chip(self, "skill: " .. submitted.pending_skill.name)
    self.pending_skill = nil
  end
  if self.skill_catalog == submitted.skill_catalog then
    self.skill_catalog = nil
  end
end

---Report the staged material that would be lost with this view.
---@param self louiselm.ui.ChatDraft
---@return louiselm.ui.StagedContext staged Fresh summary, excluding the hidden catalog.
function Draft:staged_context()
  return {
    contexts = #self.contexts,
    pending_skill = self.pending_skill ~= nil,
  }
end

return M
